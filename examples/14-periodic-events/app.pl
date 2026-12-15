use v5.26;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;
use JSON::PP ();

# A periodic background event source, rooted in the lifespan scope, plus the
# rendezvous that lets request handlers (/next, /stream) wait for its ticks.
#
# An event-driven app is a TREE of futures. Long-lived background work belongs
# on a branch of that tree -- here, a Future::Selector held in the lifespan
# handler's frame, which the server keeps alive for the whole life of the app.
# Nothing is held in a file-scoped variable, so nothing is silently dropped, and
# because the selector propagates failures, a crashing source surfaces (the
# server logs it) instead of vanishing.
#
# Anti-pattern, for contrast: starting the source at file scope and pinning it in
# an `our` (or a bare `my`, which is worse -- it is garbage-collected the moment
# the app file finishes loading and dies with a cryptic "lost its returning
# future" warning). That is a future with no parent in the tree. Give it a parent
# instead: the lifespan scope.

# The rendezvous: a tiny event hub the source publishes to and requests wait on.
#
# This is the RIGHT shape for sharing mutable data through $scope->{state}. Each
# request scope receives a *shallow copy* of the lifespan state: the top-level
# keys are private to that scope, but the values (object references) are shared.
# So we store ONE hub object in the lifespan and let every request reach it
# through that shared reference -- nobody ever *replaces* a top-level state key
# (which would only change one scope's copy and silently desync the rest). The
# hub owns its waiter list and only ever mutates it in place.
package TickHub {
    sub new { bless { count => 0, beats => 0, waiters => {} }, shift }

    sub count { $_[0]{count} }
    sub beats { $_[0]{beats} }

    # Subscribe to the next tick: returns a Future that resolves with the new
    # tick count. Non-blocking -- the caller awaits it while others are served.
    sub next_tick {
        my ($self, $conn) = @_;
        my $id = ++$self->{serial};
        my $tick = $self->{waiters}{$id} = Future->new;
        # Raw Future bookkeeping. Retire this listener without stopping the worker.
        my $registration = $conn->on_end(sub {
            my $pending = delete $self->{waiters}{$id} or return;
            $pending->done(undef);
        });
        $tick->on_ready(sub { $registration->remove });
        return $tick;
    }

    sub publish {
        my ($self) = @_;
        my $count = ++$self->{count};
        # A reader may resubscribe synchronously. Wake only the old readers.
        for my $id (keys %{ $self->{waiters} }) {
            my $tick = delete $self->{waiters}{$id} or next;
            $tick->done($count) unless $tick->is_ready;
        }
        return;
    }

    # A second, slower source -- it has no subscribers, it just advances a counter.
    sub beat { $_[0]{beats}++; return; }
}

async sub handle_lifespan {
    my ($scope, $receive, $send) = @_;

    # Store the hub ONCE. Every request scope sees this same object through the
    # shallow copy of state (see TickHub above).
    my $state = $scope->{state} //= {};
    my $hub   = $state->{ticks} = TickHub->new;

    # Wait for startup, then announce we are ready.
    while (1) {
        my $event = await $receive->();
        last if $event->{type} eq 'lifespan.startup';
    }
    await $send->({ type => 'lifespan.startup.complete' });

    # The two timers belong to the worker. A request only owns its
    # subscription to the next tick, so losing a request stops neither timer.
    my ($ticker, $heartbeat);
    my $sources = (async sub {
        my $selector = Future::Selector->new;
        $selector->add(data => 'tick', f => $ticker = Future::IO->sleep(2));
        $selector->add(data => 'beat', f => $heartbeat = Future::IO->sleep(5));
        while (1) {
            my %ready = await $selector->select;
            if ($ready{tick}) {
                $hub->publish;
                $selector->add(data => 'tick', f => $ticker = Future::IO->sleep(2));
            }
            if ($ready{beat}) {
                $hub->beat;
                $selector->add(data => 'beat', f => $heartbeat = Future::IO->sleep(5));
            }
        }
    })->();

    $sources->on_ready(sub {
        $ticker->cancel if $ticker && !$ticker->is_ready;
        $heartbeat->cancel if $heartbeat && !$heartbeat->is_ready;
    });

    # On shutdown the worker has finished with both timers.
    my $shutdown = (async sub {
        while (1) {
            my $event = await $receive->();
            return if $event->{type} eq 'lifespan.shutdown';
        }
    })->();
    await Future->wait_any($shutdown, $sources);

    await $send->({ type => 'lifespan.shutdown.complete' });
}

async sub handle_http {
    my ($scope, $send) = @_;

    my $conn = $scope->{'pagi.connection'};
    return unless $conn->is_connected;
    my $hub = $scope->{state}{ticks};

    if (($scope->{path} // '/') eq '/stream') {
        # A long-running stream driven by events OUTSIDE this handler: each tick
        # the background source publishes, this loop relays it -- one NDJSON line
        # per tick -- until the client disconnects. The handler produces nothing
        # of its own.
        await $send->({
            type    => 'http.response.start',
            status  => 200,
            headers => [ ['content-type', 'application/x-ndjson'] ],
        });

        while ($conn->is_connected) {
            my $tick = await $hub->next_tick($conn);
            last unless $conn->is_connected;

            await $send->({
                type => 'http.response.body',
                body => qq({"tick":$tick}\n),
                more => 1,
            });
        }
        return;
    }

    if (($scope->{path} // '/') eq '/next') {
        # "Listen" for the next tick. Non-blocking -- other requests are served
        # while this one waits.
        my $tick = await $hub->next_tick($conn);
        await reply($conn, $send, 200, { tick => $tick }) if $conn->is_connected;
    }
    else {
        await reply($conn, $send, 200,
            { count => $hub->count, beats => $hub->beats,
              hint => 'GET /next to wait for the next tick' });
    }
}

async sub reply {
    my ($conn, $send, $status, $data) = @_;
    await $send->({
        type    => 'http.response.start',
        status  => $status,
        headers => [ ['content-type', 'application/json'] ],
    });
    return unless $conn->is_connected;
    await $send->({
        type => 'http.response.body',
        body => JSON::PP::encode_json($data),
        more => 0,
    });
}

my $app = async sub {
    my ($scope, $receive, $send) = @_;

    return await handle_lifespan($scope, $receive, $send) if $scope->{type} eq 'lifespan';
    return await handle_http($scope, $send) if $scope->{type} eq 'http';

    # Decline any other scope by raising -- the canonical PAGI idiom.
    die "Unsupported scope type: $scope->{type}";
};

$app;
