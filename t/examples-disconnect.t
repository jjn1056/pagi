use strict;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use FindBin;

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

# Every asynchronous transition below has an explicit input, timer or send gate.
$SIG{ALRM} = sub { die "example timed out\n" };
alarm 20;

use lib "$FindBin::Bin/lib";
use ExampleConnection;

my %apps;
my $selectors = eval { require Future::Selector; 1 };
for my $id (qw(02 04 05 13 18 19 20 21)) {
    next if !$selectors && $id eq '18';
    next if $id eq '21' && !eval { require WWW::Form::UrlEncoded; 1 };
    my ($file) = glob "$FindBin::Bin/../examples/$id-*/app.pl";
    $apps{$id} = eval "package Example$id; do \$file" or die "$id: $@ $!";
}

my $late_send;
my (@timers, @events, @queue, $input, $conn, $hold, $gate, @warnings);
no warnings 'redefine';
local *Future::IO::sleep = sub {
    my $timer = Future->new;
    push @timers, $timer;
    return $timer;
};
local $SIG{__WARN__} = sub { push @warnings, @_ };

sub deliver {
    my ($event) = @_;
    if ($input && !$input->is_ready) { $input->done($event) }
    else { push @queue, $event }
}

sub run_app {
    my ($id, $held, $query) = @_;
    plan skip_all => 'requires WWW::Form::UrlEncoded' if $id eq '21' && !$apps{$id};
    @timers = @events = @queue = @warnings = ();
    $input = undef;
    $late_send = undef;
    $hold = $held;
    $gate = Future->new;
    $conn = ExampleConnection->new;
    my $type = $id =~ /^(04|18|19)$/ ? 'websocket' : $id =~ /^(02|20)$/ ? 'http' : 'sse';
    deliver({type => 'websocket.connect'}) if $type eq 'websocket';
    return $apps{$id}->({type => $type, 'pagi.connection' => $conn, query_string => $query},
        sub { @queue ? Future->done(shift @queue) : ($input = Future->new) },
        sub {
            return $late_send = Future->new unless $conn->is_connected;
            push @events, $_[0];
            return $hold && @events == $hold ? $gate : Future->done;
        });
}
sub types { [map { $_->{type} } @events] }
sub tick { $timers[-1]->done }

subtest 'the mini-framework route owns the timer and suppresses a late reply' => sub {
    my $app = do "$FindBin::Bin/../examples/mini-framework/app.pl" or die $@ || $!;
    for my $leave (0, 1) {
        my $connection = ExampleConnection->new;
        my @sent;
        my $call = $app->({type => 'http', method => 'GET', path => '/slow/3',
            'pagi.connection' => $connection}, sub { die 'unexpected receive' },
            sub { push @sent, $_[0]; Future->done });
        ok !$call->is_ready;
        if ($leave) {
            $connection->end;
            ok $timers[-1]->is_cancelled;
            is \@sent, [];
        } else {
            tick();
            is $sent[-1]{body}, "Waited 3s without blocking another request.\n";
        }
        ok $call->is_done;
    }
};

subtest '02 waits for a wrapped send and skips trailers when the last body send fails' => sub {
    my $app = run_app('02', 2);
    is types(), [qw(http.response.start http.response.body)], 'first chunk without a request event';
    ok !$input, 'no request body read';
    $conn->end;
    ok !$app->is_ready && !$gate->is_ready;
    $gate->fail("audit failed\n");
    is scalar $app->failure, "audit failed\n";
    is types(), [qw(http.response.start http.response.body)];
    $app = run_app('02', 4);
    tick(); tick();
    is $events[-1]{body}, "Chunk 3\n";
    is $events[-1]{more}, 0, 'the last data chunk ends the body';
    $conn->end;
    is \@warnings, ["Client left early: client_closed\n"], 'logs even while the send is pending';
    $gate->fail("peer left\n", 'pagi.disconnected', 'client_closed');
    is [$app->failure], ["peer left\n", 'pagi.disconnected', 'client_closed'];
    is scalar @events, 4, 'no trailers';

    $app = run_app('02');
    tick(); tick();
    ok $app->is_done;
    is scalar @timers, 2, 'pause only between chunks';
    is [map { $_->{more} } grep { $_->{type} eq 'http.response.body' } @events],
        [1, 1, 0], 'no extra empty body';
    is $events[-1]{type}, 'http.response.trailers';
    is \@warnings, [], 'clean completion is quiet';
};

subtest '04 echoes bytes and empty text, bye sends one Close' => sub {
    my $app = run_app('04');
    deliver({type => 'websocket.receive', text => ''});
    deliver({type => 'websocket.receive', bytes => "\x00\xff"});
    deliver({type => 'websocket.receive', text => 'bye'});
    ok $app->is_done;
    is types(), [qw(websocket.accept websocket.send websocket.send websocket.close)];
    is $events[1]{text}, '';
    is $events[2]{bytes}, "\x00\xff";
    is $events[-1]{code}, 1000;
    like $warnings[0], qr/goodbye/;
};

subtest 'a peer can leave before the WebSocket handshake' => sub {
    for my $id (qw(04 18 19)) {
        next unless $apps{$id};
        my $reads = 0;
        my $call = $apps{$id}->({type => 'websocket', 'pagi.connection' => ExampleConnection->new},
            sub { die 'extra receive' if $reads++; Future->done({type => 'websocket.disconnect'}) },
            sub { die 'unexpected accept' });
        ok $call->is_done, "$id returns without accepting";
    }
};

subtest '13 works with a transport that only reports buffered_amount' => sub {
    my $connection = ExampleConnection->new;
    my $buffer = bless { bytes => 40_000 }, 'Local::Buffer';
    sub Local::Buffer::buffered_amount { $_[0]{bytes} }
    my @sent;
    my $call = $apps{'13'}->({type => 'sse', 'pagi.connection' => $connection, 'pagi.transport' => $buffer},
        sub { die 'unexpected receive' }, sub { push @sent, $_[0]{type}; Future->done });
    tick();
    is \@sent, ['sse.start'], 'skip the stale reading';
    $buffer->{bytes} = 0;
    tick() if !$call->is_ready;
    is \@sent, ['sse.start', 'sse.send'], 'send the next reading';
    $connection->end;
    tick() if !$call->is_ready;
    ok $call->is_done;
};

for my $id (qw(02 05 13)) {
    subtest "$id disconnect during a short wait" => sub {
        my $app = run_app($id);
        tick() unless $id eq '02';  # HTTP sends the first chunk immediately.
        my $expected = $id eq '02' ? [qw(http.response.start http.response.body)]
                                   : [qw(sse.start sse.send)];
        is types(), $expected;
        ok !$input, 'no receive for disconnect detection';
        $conn->end;
        ok !$timers[-1]->is_ready && !$app->is_ready, 'the current wait continues';
        tick() unless $timers[-1]->is_ready;
        if ($id eq '13') {
            ok $app->is_done;
            is types(), $expected, 'flow control example stops before sampling again';
        } else {
            ok $late_send && !$app->is_ready, 'the application awaits the late send';
            $late_send->fail("peer left\n", 'pagi.disconnected', $conn->disconnect_reason) if $late_send;
            ok $app->is_failed, 'the first attempted send after the pause fails';
            is [($app->failure)[1,2]], ['pagi.disconnected', 'client_closed'] if $app->is_failed;
            is types(), $expected, 'no more output or terminal event';
        }
    };
}

subtest '05 observes a send failure after disconnect' => sub {
    my $app = run_app('05', 2);
    tick();
    $conn->end;
    ok !$app->is_ready;
    $gate->fail("late\n");
    is scalar $app->failure, "late\n";
    is types(), [qw(sse.start sse.send)];
};

subtest '21 decodes query parameters and uses the last value' => sub {
    my $app = run_app('21', 0, 'n=3&%6E=%31&every=0');
    tick();
    ok $app->is_done;
    is types(), [qw(sse.start sse.send sse.close)];
};

subtest '21 interrupts a long private timer on disconnect' => sub {
    my $app = run_app('21', 0, 'every=300');
    $conn->end;
    ok $timers[-1]->is_cancelled;
    ok $app->is_done;
    is types(), ['sse.start'];
    like $warnings[0], qr/client_closed/;
};

subtest '21 retires each end observer before sending' => sub {
    my $app = run_app('21', 3, 'every=300');
    tick();
    is scalar keys %{$conn->{hooks}}, 1, 'only the second timer is waiting';
    tick();
    is scalar keys %{$conn->{hooks}}, 0, 'no timer callback during the send';
    $conn->end;
    ok !$app->is_ready && !$gate->is_ready, 'still awaiting the send';
    $gate->fail("audit failed\n", 'audit');
    is [$app->failure], ["audit failed\n", 'audit'];
};

subtest '18 input across a held tick and one owner of Close' => sub {
    plan skip_all => 'requires Future::Selector' unless $selectors;
    my $app = run_app('18', 2);
    tick();
    deliver({type => 'websocket.receive', text => 'hello'});
    is scalar @events, 2;
    $gate->done;
    is $events[-1]{text}, 'you said: HELLO';
    deliver({type => 'websocket.receive', text => 'bye'});
    ok $app->is_done && $timers[-1]->is_cancelled;
    is types(), [qw(websocket.accept websocket.send websocket.send websocket.close)];
    $app = run_app('18');
    deliver({type => 'websocket.disconnect'});
    ok $app->is_done && $timers[-1]->is_cancelled;
    is types(), ['websocket.accept'];
};

subtest '18 a failed tick send releases the bare server read' => sub {
    plan skip_all => 'requires Future::Selector' unless $selectors;
    my $app = run_app('18', 2);
    tick();
    ok !$input->is_ready, 'the read survived the tick';
    $gate->fail("write failed\n");
    ok $input->is_cancelled, 'the app owns this read';
    ok $app->is_failed;
    is scalar $app->failure, "write failed\n" if $app->is_failed;
    is types(), [qw(websocket.accept websocket.send)];
    $app->cancel unless $app->is_ready;
};

subtest '19 shutdown counts only successful session saves' => sub {
    local $apps{19} = do {
        package Example19Count;
        do "$FindBin::Bin/../examples/19-shutdown-cleanup/app.pl" or die $@ || $!;
    };
    my $log = '';
    open local *STDERR, '>', \$log or die $!;
    my $stop = Future->new;
    my @reads = (Future->done({type => 'lifespan.startup'}), $stop);
    my @sent;
    my $run = $apps{19}->({type => 'lifespan'}, sub { shift @reads or die 'extra receive' },
        sub { push @sent, $_[0]{type}; Future->done });
    is \@sent, ['lifespan.startup.complete'];
    ok !$run->is_ready;

    my $saved = run_app('19');
    deliver({type => 'websocket.disconnect', code => 1000});
    tick();
    ok $saved->is_done;
    my $failed = run_app('19');
    deliver({type => 'websocket.disconnect', code => 1000});
    $timers[0]->fail("store failed\n", 'store');
    is [$failed->failure], ["store failed\n", 'store'];

    unlike $log, qr/shutdown:/;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
    is \@reads, [];
    is \@sent, [qw(lifespan.startup.complete lifespan.shutdown.complete)];
    like $log, qr/^shutdown: 1 session\(s\) saved$/m;
};

subtest '19 saves the message before propagating a failed acknowledgement' => sub {
    my $log = '';
    open local *STDERR, '>', \$log or die $!;
    my $app = run_app('19', 2);
    deliver({type => 'websocket.receive', text => 'hello'});
    is $events[-1]{text}, 'noted: 1';
    $conn->end;
    ok !$app->is_ready && !@timers, 'wait for the acknowledgement to settle';
    my @failure = ("peer left\n", 'pagi.disconnected', 'client_closed');
    $gate->fail(@failure);
    is scalar @timers, 1, 'started exactly one save';
    ok !$app->is_ready, 'the caller still owns the pending save';
    tick() if @timers;
    like $log, qr/saved 1 message/, 'includes the unacknowledged message';
    is [$app->failure], \@failure;
    is types(), [qw(websocket.accept websocket.send)];
};

subtest '19 the server identifies shutdown even if a peer uses the same Close' => sub {
    for my $reason (qw(client_closed server_shutdown)) {
        my $log = '';
        open local *STDERR, '>', \$log or die $!;
        my $app = run_app('19');
        $conn->end($reason);
        deliver({type => 'websocket.disconnect', code => 1012, reason => 'server_shutdown'});
        my $why = $reason eq 'server_shutdown' ? 'server shutdown' : 'client left';
        like $log, qr/ended \(\Q$why\E, code 1012\)/;
        ok !$app->is_ready, 'wait for the session store';
        tick();
        ok $app->is_done;
        like $log, qr/saved 0 message/;
        is types(), ['websocket.accept'];
    }
};

subtest '19 preserves an independent read error if saving also fails' => sub {
    my $app = run_app('19');
    $input->fail("read audit failed\n", 'audit', 42);
    ok !$app->is_ready, 'a failed receive also starts cleanup';
    $timers[0]->fail("store failed\n", 'store') if @timers;
    is [$app->failure], ["store failed\n", 'store'];
    like \@warnings, [qr/read audit failed/];
};

subtest '19 optional Tools variant waits for the save and preserves independent errors' => sub {
    plan skip_all => 'requires PAGI::Tools with with_cleanup'
        unless eval { require PAGI::Utils; PAGI::Utils->can('with_cleanup') };
    local $apps{19} = do {
        package Example19Tools;
        do "$FindBin::Bin/../examples/19-shutdown-cleanup/with-cleanup.pl" or die $@ || $!;
    };
    my $log = '';
    open local *STDERR, '>', \$log or die $!;
    my @lost = ("peer left\n", 'pagi.disconnected', 'client_closed');
    my @store = ("store failed\n", 'store', 42);
    for my $fail_save (0, 1) {
        my $app = run_app('19', 2);
        deliver({type => 'websocket.receive', text => 'hello'});
        $conn->end;
        is \@timers, [], 'the acknowledgement is still pending';
        $gate->fail(@lost);
        is scalar @timers, 1;
        ok !$app->is_ready, 'save is pending';
        $fail_save ? $timers[0]->fail(@store) : tick();
        is [$app->failure], $fail_save ? \@store : \@lost;
    }
    like $log, qr/saved 1 message/;

    my $app = run_app('19');
    my @audit = ("read audit failed\n", 'audit', 7);
    $input->fail(@audit);
    $timers[0]->fail(@store);
    is [$app->failure], \@audit;
    like \@warnings, [qr/store failed/];
};

subtest '20 echoes before EOF and waits for each send before reading again' => sub {
    my $app = run_app('20', 2);
    my $first = $input;
    deliver({type => 'http.request', body => "3\n-", more => 1});
    is $events[1]{body}, "got 3, total 3\n";
    is $input, exact_ref($first), 'no second read during a slow write';
    ok !$app->is_ready && !$gate->is_ready;
    $gate->done;
    ok !$input->is_ready, 'waiting for the rest of the number';
    deliver({type => 'http.request', body => '1', more => 0});
    ok $app->is_done;
    is [map { $_->{body} } @events[1..$#events]],
        ["got 3, total 3\n", "got -1, total 2\n", "done: 2 numbers, total 2\n"];
    is [map { $_->{more} } @events[1..$#events]], [1, 1, 0];
};

subtest '20 a failed read never completes a partial line or sends the summary' => sub {
    my $app = run_app('20');
    deliver({type => 'http.request', body => "5\n1", more => 1});
    my @failure = ("upload cut short\n", 'pagi.disconnected', 'client_closed');
    $conn->end;
    $input->fail(@failure);
    is [$app->failure], \@failure;
    is types(), [qw(http.response.start http.response.body)];
    is $events[-1]{body}, "got 5, total 5\n";
};

subtest '20 a failed echo stops the remaining lines and summary' => sub {
    my $app = run_app('20', 2);
    deliver({type => 'http.request', body => "3\n4\n", more => 0});
    $conn->end;
    ok !$app->is_ready, 'still owns the pending send';
    my @failure = ("audit failed\n", 'audit', 42);
    $gate->fail(@failure);
    is [$app->failure], \@failure;
    is types(), [qw(http.response.start http.response.body)];
};

for my $failure ('', 'tick', 'error', 'close', 'source') {
    subtest "21 deadline cleanup and " . ($failure || 'success') => sub {
        my $source = $failure eq 'source' || $failure eq 'error';
        my $held = $failure eq 'close' ? 3 : $failure && $failure ne 'source' ? 2 : 0;
        my $app = run_app('21', $held, 'n=1&every=0&deadline=5' . ($source ? '&fail=1' : ''));
        tick();
        if ($held) {
            ok !$app->is_ready;
            my $error = bless {}, 'Local::SendError';
            $gate->fail($error);
            is scalar $app->failure, exact_ref($error);
        } else { ok $app->is_done }
        is $events[1]{event}, $source ? 'error' : 'tick';
        is types(), $held == 2 ? [qw(sse.start sse.send)] : [qw(sse.start sse.send sse.close)];
        ok $timers[0]->is_cancelled, 'deadline disarmed';
        if ($source) { like $warnings[0], qr/feed source failed/ }
        elsif (!$failure) { like $warnings[0], qr/feed completed/ }
        else { is \@warnings, [] }
    };
}
subtest '21 a disconnect during the last event needs no close' => sub {
    for my $query ('n=1', 'fail=1') {
        my $app = run_app('21', 2, $query);
        tick();
        $conn->end;
        ok !$app->is_ready && !$gate->is_ready;
        $gate->done;
        ok $app->is_done && !$late_send, 'no late write';
        is types(), [qw(sse.start sse.send)];
        is $events[-1]{event}, $query eq 'n=1' ? 'tick' : 'error';
    }
};

subtest '21 a broken timer is not a feed outage' => sub {
    my $app = run_app('21', 0, 'n=1&deadline=5');
    $timers[1]->fail("clock failed\n", 'clock', 42);
    is [$app->failure], ["clock failed\n", 'clock', 42], 'pass the original failure to the caller';
    is types(), ['sse.start'], 'no recovery send';
    ok $timers[0]->is_cancelled, 'deadline disarmed';
};

for my $query ('n=1', 'n=1&deadline=0') {
    subtest "21 only the tick timer for $query" => sub {
        my $app = run_app('21', 0, $query);
        is scalar @timers, 1;
        tick();
        ok $app->is_done;
        is types(), [qw(sse.start sse.send sse.close)];
        is scalar keys %{$conn->{hooks}}, 0;
    };
}

subtest '21 deadline interrupts idle wait' => sub {
    my $app = run_app('21', 0, 'every=300&deadline=2');
    $timers[0]->done;
    ok $app->is_done && $timers[1]->is_cancelled;
    is types(), ['sse.start'];
    like $warnings[0], qr/app_abort/;
};

for my $held (2, 3) {
    my $event = $held == 2 ? 'sse.send' : 'sse.close';
    my $query = $held == 2 ? 'deadline=2' : 'n=1&deadline=2';
    for my $outcome (qw(success failure)) {
        subtest "21 deadline during $event preserves $outcome" => sub {
            my $app = run_app('21', $held, $query);
            tick();
            is $events[-1]{type}, $event;
            is scalar keys %{$conn->{hooks}}, 0, 'tick observer retired';

            $timers[0]->done;
            is $conn->disconnect_reason, 'app_abort';
            is $conn->disconnect_detail, 'gave up after 2s';
            ok !$gate->is_ready && !$app->is_ready, 'middleware still owns the write';

            if ($outcome eq 'failure') {
                my @failure = ("audit failed\n", 'audit', 37);
                $gate->fail(@failure);
                is [$app->failure], \@failure;
            } else {
                $gate->done;
                ok $app->is_done;
            }
            is scalar @events, $held;
            ok !$late_send, 'no late close';
            is scalar keys %{$conn->{hooks}}, 0;
            ok !grep { !$_->is_ready } @timers;
        };
    }
}

alarm 0;
done_testing;
