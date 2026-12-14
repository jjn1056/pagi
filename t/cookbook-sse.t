#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

# Runs PAGI::Cookbook's "Broadcasting events" recipe as published: the code
# block is taken from the POD, not copied here, so the test fails if the
# recipe does.

BEGIN {
    eval { require Future::IO; require IO::Async::Loop; 1 }
        or plan skip_all => 'Future::IO and IO::Async required';
}

use FindBin;
use Future::AsyncAwait;
use IO::Async::Loop;
use Future::IO::Impl::IOAsync;

{
    package Local::Subscriber;
    sub is_connected { !$_[0]{gone} }
    sub cancel_on_end {
        my ($self, $start) = @_;
        my $read = $self->{read} = $start->();
        return $read if $read->is_ready;
        my $result = $self->{wait} = Future->new;
        $read->on_done(sub { $result->done(@_) });
        return $result;
    }
    sub disconnect {
        my ($self) = @_;
        $self->{gone} = 1;
        return unless $self->{read} && !$self->{read}->is_ready;
        $self->{read}->cancel;
        $self->{wait}->done;
    }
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
    my ($code) = $section =~ /^(    my \$app = async sub \{.*?^    \};)$/ms
        or die "no 'my \$app = async sub' block in '$heading'";
    my $app = eval "use Future::AsyncAwait; use Future::IO; $code; \$app" or die $@;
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
    my $send = async sub { push @sent, $_[0] };

    $loop->await($app->({ type => 'sse', 'pagi.connection' => $conn }, $receive, $send));

    is([map { $_->{type} } @sent],
        ['sse.start', 'sse.send', 'sse.send', 'sse.send', 'sse.close'],
        'it starts the stream, sends the three events, and closes it');
    is([map { $_->{data} } grep { $_->{type} eq 'sse.send' } @sent], ['1', '2', 'finished'],
        'in order');
};

subtest 'Broadcasting events: a client that leaves gets no more events and no close' => sub {
    my $app = recipe('Broadcasting events');

    # The client leaves after the first event goes out.
    my $gone = $loop->new_future;
    my @receives = ({ type => 'sse.request', body => '', more => 0 });
    my $receive = sub { @receives ? Future->done(shift @receives) : $gone };
    my $conn = bless {}, 'Local::Subscriber';
    my @sent;
    my $send = async sub {
        push @sent, $_[0];
        $conn->{gone} = 1 if $_[0]{type} eq 'sse.send';
        $gone->done({ type => 'sse.disconnect', reason => 'client_closed' })
            if $_[0]{type} eq 'sse.send' && !$gone->is_ready;
    };

    $loop->await($app->({ type => 'sse', 'pagi.connection' => $conn }, $receive, $send));

    is([map { $_->{type} } @sent], ['sse.start', 'sse.send'],
        'one event, then nothing: no terminal event after the client left');
};

{
    package Local::Feed;
    sub next_event { ++$_[0]{pulls}; return shift @{$_[0]{events}} }
    sub pause { ++$_[0]{paused} }
    sub resume { ++$_[0]{resumed} }
    sub cancel { ++$_[0]{cancelled}; return Future->done }
    package Local::Transport;
    sub on_high_water { $_[0]{high} = $_[1] }
    sub on_drain { $_[0]{low} = $_[1] }
}

my ($feed, $update);
sub subscribe_to_feed { $feed }
sub next_update { $update }

for my $exit (qw(audit idle eof)) {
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
        if ($exit eq 'audit') {
            $conn->disconnect;
            ok !$call->is_ready && !$feed->{cancelled};
            $audit->fail("audit failed\n");
            is scalar $call->failure, "audit failed\n";
        } else {
            $audit->done;
            if ($exit eq 'idle') {
                $conn->disconnect;
                ok $next->is_cancelled;
            }
            ok $call->is_done;
        }
        is $feed->{cancelled}, 1;
        is \@sent, [qw(sse.start sse.send), ($exit eq 'eof' ? 'sse.close' : ())];
    };
}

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
