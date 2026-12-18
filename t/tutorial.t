#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use FindBin;

# Skip if Future::IO is not installed
BEGIN {
    eval { require Future::IO; 1 }
        or plan skip_all => 'Future::IO required for tutorial tests';
}

use Future::AsyncAwait;
use IO::Async::Loop;

# Load the IO::Async implementation for Future::IO
# This is what a PAGI server does at startup
use Future::IO::Impl::IOAsync;

my $loop = IO::Async::Loop->new;

# Run the published handlers so the tests exercise what readers copy.
my %examples;
sub example {
    my ($section) = @_;
    return $examples{$section} if $examples{$section};
    open my $fh, '<', "$FindBin::Bin/../lib/PAGI/Tutorial.pod" or die $!;
    my $pod = do { local $/; <$fh> };
    my ($part) = grep { /^\Q$section\E / } split /^=head2 /m, $pod;
    my ($code) = ($part // '') =~ /(^  use strict;.*?^  \\&app;)/ms
        or die "No app in section $section";
    (my $package = $section) =~ tr/./_/;
    my $app = eval "package Example$package; $code";
    die $@ if $@;
    return $examples{$section} = $app;
}

# =============================================================================
# Test: Hello World app (Section 1.3)
# =============================================================================
subtest 'hello world app' => sub {
    my @events;
    my $send = async sub { push @events, shift };
    my $receive = async sub { { type => 'http.request', body => '', more => 0 } };
    my $scope = { type => 'http' };

    my $app = example('1.3');
    $loop->await($app->($scope, $receive, $send));

    is scalar(@events), 2, 'sent 2 events';
    is $events[0]{type}, 'http.response.start', 'first event is response.start';
    is $events[0]{status}, 200, 'status is 200';
    is $events[1]{type}, 'http.response.body', 'second event is response.body';
    is $events[1]{body}, 'Hello, World!', 'body is correct';
};

# =============================================================================
# Test: Future::IO->sleep (Section 1.4)
# =============================================================================
subtest 'Future::IO sleep' => sub {
    use Future::IO;
    use Time::HiRes qw(time);

    my $start = time();
    $loop->await(Future::IO->sleep(0.1));
    my $elapsed = time() - $start;

    # Use Time::HiRes for more accurate timing
    ok $elapsed >= 0.05, "sleep waited at least 0.05 seconds (got $elapsed)";
    ok $elapsed < 2, 'sleep did not wait too long';
};

# =============================================================================
# Test: Non-blocking app with sleep (Section 1.4)
# =============================================================================
subtest 'non-blocking app with sleep' => sub {
    use Future::IO;

    my @events;
    my $send = async sub { push @events, shift };
    my $receive = async sub { { type => 'http.request', body => '', more => 0 } };
    my $scope = { type => 'http' };

    my $app = async sub {
        my ($scope, $receive, $send) = @_;

        # Async sleep (doesn't block) - loop-agnostic!
        await Future::IO->sleep(0.01);

        await $send->({
            type => 'http.response.start',
            status => 200,
            headers => [['content-type', 'text/plain']],
        });

        await $send->({
            type => 'http.response.body',
            body => 'Non-blocking operations completed!',
        });
    };

    $loop->await($app->($scope, $receive, $send));

    is scalar(@events), 2, 'sent 2 events';
    is $events[1]{body}, 'Non-blocking operations completed!', 'body is correct';
};

subtest 'reading request body' => sub {
    my $app = example('2.3');
    my @sent;
    my $send = sub { push @sent, $_[0]; Future->done };
    my @chunks = (
        { type => 'http.request', body => 'Hello, ', more => 1 },
        { type => 'http.request', body => 'PAGI!', more => 0 },
    );
    $app->({type => 'http'}, sub { Future->done(shift @chunks) }, $send)->get;
    is $sent[1]{body}, 'You sent: Hello, PAGI!';
    @sent = ();
    my $call = $app->({type => 'http'}, sub { Future->fail("gone\n", 'pagi.disconnected', 'client_closed') }, $send);
    is [($call->failure)[1,2]], ['pagi.disconnected', 'client_closed'];
    like dies { $app->({type => 'http'}, sub { Future->done({type => 'http.disconnect'}) }, $send)->get },
        qr/incomplete/i, 'early completion cannot be mistaken for EOF';
    is \@sent, [], 'no response to an interrupted upload';
};

subtest 'websocket echo' => sub {
    my $app = example('2.4');
    my @sent;
    my $send = sub { push @sent, $_[0]; Future->done };
    my @frames = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'Hello!' },
        { type => 'websocket.receive', bytes => "\0" },
        { type => 'websocket.disconnect', code => 1000, reason => 'Normal' },
    );
    $app->({type => 'websocket'}, sub { Future->done(shift @frames) }, $send)->get;
    is \@sent, [
        { type => 'websocket.accept' },
        { type => 'websocket.send', text => 'Echo: Hello!' },
        { type => 'websocket.send', bytes => "\0" },
    ];
    @sent = ();
    $app->({type => 'websocket'}, sub { Future->done({type => 'websocket.disconnect'}) }, $send)->get;
    is \@sent, [], 'a peer that left during the handshake gets no accept';
};

{ package Local::Viewer; sub is_connected { !$_[0]{gone} } }

for my $type (qw(sse http)) {
    subtest "$type stops after a disconnect during sleep" => sub {
        my $app = example($type eq 'sse' ? '2.5' : '2.6');
        my $conn = bless {}, 'Local::Viewer';
        my $scope = {type => $type, 'pagi.connection' => $conn};
        my (@sent, $timer);
        my $send = sub {
            return Future->fail("peer left\n", 'pagi.disconnected', 'client_closed') if $conn->{gone};
            push @sent, $_[0];
            return Future->done;
        };
        no warnings 'redefine';
        local *Future::IO::sleep = sub { $timer = Future->new };
        my $call = $app->($scope, sub { die 'unexpected read' }, $send);
        is scalar @sent, 2, 'start and first chunk';
        $conn->{gone} = 1;
        $timer->done;
        ok $call->is_failed, 'handler reports a failed send';
        is [($call->failure)[1,2]], ['pagi.disconnected', 'client_closed'] if $call->is_failed;
        is scalar @sent, 2, 'no more output';
        $call->cancel unless $call->is_ready;
    };
}

subtest 'streaming response' => sub {
    my $app = example('2.6');
    my @sent;
    my $scope = {type => 'http', 'pagi.connection' => bless({}, 'Local::Viewer')};
    no warnings 'redefine';
    local *Future::IO::sleep = sub { Future->done };
    $app->($scope, sub { die 'unexpected read' }, sub { push @sent, $_[0]; Future->done })->get;
    is shift(@sent)->{type}, 'http.response.start';
    is [map { $_->{body} } @sent], [(map { "Chunk $_\n" } 1..5), "Done!\n"];
    is [map { $_->{more} // 0 } @sent], [1, 1, 1, 1, 1, 0];
};

# =============================================================================
# Test: Correct async pattern - awaiting (Section 2.9)
# =============================================================================
subtest 'correct async pattern - await sleep' => sub {
    use Future::IO;

    my @events;
    my $send = async sub { push @events, shift };
    my $scope = { type => 'http' };

    my $app = async sub {
        my ($scope, $receive, $send) = @_;

        # Wait for the delay
        await Future::IO->sleep(0.01);

        # Now send response (still within the app's Future)
        await $send->({
            type => 'http.response.start',
            status => 200,
            headers => [['content-type', 'text/plain']],
        });

        await $send->({
            type => 'http.response.body',
            body => 'Hello after delay',
        });
    };

    $loop->await($app->($scope, undef, $send));

    is scalar(@events), 2, 'sent 2 events after await';
    is $events[1]{body}, 'Hello after delay', 'response sent correctly';
};

done_testing;
