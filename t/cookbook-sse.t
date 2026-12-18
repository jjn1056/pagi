#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

# Load the recipes as published, including their imports and final coderef.

BEGIN {
    plan skip_all => 'cookbook recipes use Perl 5.40' if $] < 5.040;
    eval { require Future::IO; require IO::Async::Loop; 1 }
        or plan skip_all => 'Future::IO and IO::Async required';
}

use FindBin;
use Future;
use IO::Async::Loop;
use Future::IO::Impl::IOAsync;

{
    package Local::Subscriber;
    sub is_connected { !$_[0]{gone} }
    sub disconnect {
        my ($self) = @_;
        $self->{gone} = 1;
        $_->() for values %{$self->{hooks}};
    }
    sub end_future { $_[0]{end} ||= Future->new }
    sub on_end {
        my ($self, $cb) = @_;
        my $id = ++$self->{serial};
        $self->{hooks}{$id} = $cb;
        return bless [$self->{hooks}, $id], 'Local::Hook';
    }
    sub Local::Hook::remove { delete $_[0][0]{$_[0][1]} }
}

$SIG{ALRM} = sub { die "cookbook test timed out\n" };
alarm 15;
my $loop = IO::Async::Loop->new;

sub recipe {
    my ($heading) = @_;
    open my $fh, '<', "$FindBin::Bin/../lib/PAGI/Cookbook.pod" or die "Cookbook.pod: $!";
    my $pod = do { local $/; <$fh> };
    my ($section) = $pod =~ /^=head2 \Q$heading\E\n(.*?)^=head/ms
        or die "no '$heading' section";
    my ($code) = $section =~ /^(    use .*?^    \$app;)/ms
        or die "no complete application in '$heading'";
    my $app = eval $code;
    die "$heading: $@" if $@;
    die "$heading did not return an application" unless ref $app eq 'CODE';
    return $app;
}

subtest 'Broadcasting events: a client that stays gets every event and the close' => sub {
    my $app = recipe('Broadcasting events');

    # A GET SSE request: the first receive is sse.request; after that the
    # client stays, so later receives wait.
    my @receives = ({ type => 'sse.request', body => '', more => 0 });
    my $receive = sub { @receives ? Future->done(shift @receives) : $loop->new_future };
    my $conn = bless {}, 'Local::Subscriber';
    my @sent;
    my $send = sub { push @sent, $_[0]; return Future->done };

    $loop->await($app->({ type => 'sse', 'pagi.connection' => $conn }, $receive, $send));

    is([map { $_->{type} } @sent],
        ['sse.start', 'sse.send', 'sse.send', 'sse.send', 'sse.close'],
        'it starts the stream, sends the three events, and closes it');
    is([map { $_->{data} } grep { $_->{type} eq 'sse.send' } @sent], ['1', '2', 'finished'],
        'in order');
};

subtest 'Broadcasting events: a client that leaves gets no more events and no close' => sub {
    my $app = recipe('Broadcasting events');

    my @sent;
    my $conn = bless {}, 'Local::Subscriber';
    my $send = sub {
        return Future->fail("gone\n", 'pagi.disconnected', 'client_closed') if $conn->{gone};
        push @sent, $_[0];
        $conn->{gone} = 1 if $_[0]{type} eq 'sse.send';
        return Future->done;
    };
    no warnings 'redefine';
    local *Future::IO::sleep = sub { Future->done };
    my $call = $app->({type => 'sse', 'pagi.connection' => $conn}, sub { die 'unexpected read' }, $send);
    ok $call->is_failed, 'the next send reports the interruption';
    is [($call->failure)[1,2]], ['pagi.disconnected', 'client_closed'] if $call->is_failed;

    is([map { $_->{type} } @sent], ['sse.start', 'sse.send'],
        'one event, then nothing: no terminal event after the client left');
};

subtest 'a long interval owns only its timer' => sub {
    my $app = recipe('Interrupting a long timer on disconnect');
    my (@timers, @sent, $conn, $audit);
    no warnings 'redefine';
    local *Future::IO::sleep = sub { push @timers, Future->new; return $timers[-1] };
    my $start = sub {
        $conn = bless {}, 'Local::Subscriber';
        @timers = @sent = ();
        return $app->({ type => 'sse', 'pagi.connection' => $conn },
            sub { die 'unexpected receive' }, sub {
                push @sent, $_[0]{type};
                return $audit if $audit && $_[0]{type} eq 'sse.send';
                return Future->done;
            });
    };

    my $call = $start->();
    $timers[-1]->done;
    is scalar keys %{$conn->{hooks}}, 1, 'only the next wait has a registration';
    $conn->disconnect;
    ok $timers[-1]->is_cancelled && $call->is_done, 'disconnect wakes the idle handler';
    is \@sent, [qw(sse.start sse.send)], 'no more events or close';
    is $conn->{hooks}, {}, 'no retired timer retained';

    $call = $start->();
    $conn->{gone} = 1; # The end callback has not run yet.
    $timers[-1]->fail("clock failed\n");
    is scalar $call->failure, "clock failed\n", 'disconnect does not hide a timer failure';
    is $conn->{hooks}, {};

    $call = $start->();
    $conn->{gone} = 1; # The scope ended but its callbacks have yet to run.
    $timers[-1]->done;
    ok $call->is_done;
    is \@sent, ['sse.start'], 'no tick when timer beats end notification';
    is $conn->{hooks}, {};

    $audit = Future->new;
    $call = $start->();
    $timers[-1]->done;
    $conn->disconnect;
    $audit->done;
    ok $call->is_done;
    is scalar @timers, 1, 'a successful late send cannot start another wait';

    $audit = Future->new;
    $call = $start->();
    $timers[-1]->done;
    is $conn->{hooks}, {}, 'the timer registration is gone before the send';
    $conn->disconnect;
    ok !$call->is_ready && !$audit->is_ready, 'send middleware still owns its work';
    $audit->fail("audit failed\n");
    is scalar $call->failure, "audit failed\n", 'a late send failure survives';
    is scalar @timers, 1, 'no second timer';
};

{
    package Local::Feed;
    sub next_event { ++$_[0]{pulls}; return $_[0]{read} = shift @{$_[0]{events}} }
    sub stop { my $read = $_[0]{read}; $read->done(undef) unless $read->is_ready }
    sub pause { ++$_[0]{paused} }
    sub resume { ++$_[0]{resumed} }
    sub cancel { ++$_[0]{cancelled}; return $_[0]{cleanup} // Future->done }
    package Local::Transport;
    sub on_high_water {
        $_[0]{high} = $_[1];
        return bless [$_[0], 'high'], 'Local::Hook';
    }
    sub on_drain {
        $_[0]{low} = $_[1];
        return bless [$_[0], 'low'], 'Local::Hook';
    }
}

my ($feed, $update);
sub subscribe_to_feed { $feed }
sub next_update { $update }

for my $exit (qw(audit idle eof cleanup)) {
    subtest "flow control retains the SSE subscription through $exit" => sub {
        my $app = recipe('Pausing a producer you do not control');
        my $conn = bless {}, 'Local::Subscriber';
        my $transport = bless {}, 'Local::Transport';
        my $audit = Future->new;
        my $next = $exit eq 'eof' ? Future->done(undef) : Future->new;
        $feed = bless { events => [Future->done('first'), $next] }, 'Local::Feed';
        my @sent;
        my $call = $app->({ type => 'sse', 'pagi.connection' => $conn, 'pagi.transport' => $transport },
            sub { Future->done({type => 'sse.request', more => 0}) },
            sub { push @sent, $_[0]{type}; return $_[0]{type} eq 'sse.send' ? $audit : Future->done });
        ok !$call->is_ready, 'the GET request is not a disconnect' or return;
        is $feed->{pulls}, 1;
        $transport->{high}->();
        $transport->{low}->();
        is [$feed->{paused}, $feed->{resumed}], [1, 1];
        if ($exit eq 'cleanup') {
            $feed->{cleanup} = Future->new;
            $conn->disconnect;
            $audit->fail("peer left\n", 'pagi.disconnected', 'client_closed');
            ok !$call->is_ready, 'cleanup still in progress';
            is $transport, {}, 'the hooks are gone before cleanup';
            $feed->{cleanup}->fail("cancel failed\n", 'subscription', 57);
            is [$call->failure], ["cancel failed\n", 'subscription', 57];
        } elsif ($exit eq 'audit') {
            $conn->disconnect;
            ok !$call->is_ready && !$feed->{cancelled};
            $audit->fail("audit failed\n");
            is scalar $call->failure, "audit failed\n";
        } else {
            $audit->done;
            if ($exit eq 'idle') {
                $conn->disconnect;
                ok $next->is_done;
            }
            ok $call->is_done;
        }
        is $feed->{cancelled}, 1;
        is $transport, {}, 'neither watermark can touch the retired subscription';
        is \@sent, [qw(sse.start sse.send), ($exit eq 'eof' ? 'sse.close' : ())];
    };
}

subtest 'an update failure reaches the WebSocket caller intact' => sub {
    my $app = recipe('Keeping a slow client current instead of stale');
    my $conn = bless {}, 'Local::Subscriber';
    $update = Future->new;
    my $call = $app->({type => 'websocket', 'pagi.connection' => $conn},
        sub { Future->done({type => 'websocket.connect'}) }, sub { Future->done });
    my $error = bless {}, 'Local::UpdateError';
    $update->fail($error);
    ok $call->is_failed;
    is scalar $call->failure, exact_ref($error) if $call->is_failed;
};

subtest 'flow control stops an idle WebSocket update on disconnect' => sub {
    my $app = recipe('Keeping a slow client current instead of stale');
    my $conn = bless {}, 'Local::Subscriber';
    $update = Future->new;
    my @sent;
    my $call = $app->({type => 'websocket', 'pagi.connection' => $conn},
        sub { Future->done({type => 'websocket.connect'}) },
        sub { push @sent, $_[0]{type}; Future->done });
    $conn->disconnect;
    ok $update->is_cancelled && $call->is_done;
    is \@sent, ['websocket.accept'];
};

alarm 0;
done_testing;
