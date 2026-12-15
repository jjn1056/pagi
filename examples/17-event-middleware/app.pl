use v5.26;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

# Deliver typed ticks through $receive so layers inside this middleware
# can handle them like protocol events. Example 14 subscribes in the app.
package EventHub {
    sub new       { bless { count => 0, waiters => [] }, shift }
    sub next_tick { push @{ $_[0]{waiters} }, my $f = Future->new; return $f }
    sub publish {
        my ($self) = @_;
        ++$self->{count};
        my @waiting = splice @{ $self->{waiters} };
        $_->done($self->{count}) for grep { !$_->is_ready } @waiting;
    }
}

sub with_ticks {
    my ($inner) = @_;
    my $hub;   # created on lifespan startup; one per worker, shared by all scopes

    return async sub {
        my ($scope, $receive, $send) = @_;

        # The middleware owns the lifespan: it starts and runs the ticker here,
        # rooted in this frame, so the inner app never sees lifespan at all.
        if ($scope->{type} eq 'lifespan') {
            $hub = EventHub->new;
            while (1) { last if (await $receive->())->{type} eq 'lifespan.startup' }
            await $send->({ type => 'lifespan.startup.complete' });

            my $ticker = (async sub {
                while (1) {
                    await Future::IO->sleep(2);
                    $hub->publish;
                }
            })->();
            my $shutdown = (async sub {
                while (1) { return if (await $receive->())->{type} eq 'lifespan.shutdown' }
            })->();
            await Future->wait_any($shutdown, $ticker);

            await $send->({ type => 'lifespan.shutdown.complete' });
            return;
        }

        my $selector = Future::Selector->new;
        my ($input, $tick, $batch, %ready);

        # This example assumes a single reader with one call in flight.
        # Drain a whole batch before selecting again.
        my $wrapped_receive = async sub {
            unless (%ready) {
                $selector->add(data => 'input', f => $input = $receive->()) unless $input;
                $selector->add(data => 'tick', f => $tick = $hub->next_tick) unless $tick;
                # If the reader cancels, keep the selection for its next call.
                $batch //= $selector->select;
                %ready = await $batch->without_cancel;
                undef $batch;
            }
            if (my $event = delete $ready{input}) {
                undef $input;
                return $event->get;
            }
            my $update = delete $ready{tick};
            undef $tick;
            return { type => 'tick', count => $update->get };
        };
        my $app = Future->call($inner, $scope, $wrapped_receive, $send);
        # This outermost layer reads directly from the server. Only that
        # contract lets it discard an unused receive. If another layer
        # wraps receive, join it instead (examples 18 and 20).
        $app->on_ready(sub {
            for my $wait ($input, $tick, $batch) {
                $wait->cancel if $wait && !$wait->is_ready;
            }
        });
        return await $app;
    };
}

# The inner app only needs the event types.
my $app = async sub {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ ['content-type', 'application/x-ndjson'] ],
    });

    my $conn = $scope->{'pagi.connection'};
    while ($conn->is_connected) {
        my $event = await $receive->();
        last unless $conn->is_connected;
        if ($event->{type} eq 'tick') {
            await $send->({
                type => 'http.response.body',
                body => qq({"tick":$event->{count}}\n),
                more => 1,
            });
        }
        elsif ($event->{type} eq 'http.disconnect') {
            last;   # client went away -- stop the stream
        }
        # http.request (the request body) is ignored in this demo.
    }
};

with_ticks($app);
