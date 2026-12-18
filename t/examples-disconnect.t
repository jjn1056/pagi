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

{
    package Local::Connection;
    sub is_connected { !$_[0]{gone} }
    sub disconnect_reason { $_[0]{gone} }
    sub disconnect_detail { $_[0]{detail} }
    sub close_code { 1000 }
    sub abort { $_[0]{detail} = $_[1]; $_[0]->end('app_abort') }
    sub end {
        my ($self, $reason) = @_;
        $self->{gone} = $reason || 'client_closed';
        $_->($self->{gone}, $self->{detail}) for values %{$self->{hooks}};
        $self->{end}->done($self->{gone}) if $self->{end};
    }
    sub end_future { $_[0]{end} ||= Future->new }
    # This fixture only simulates abnormal endings.
    sub on_disconnect { shift->on_end(@_) }
    sub on_end {
        my ($self, $cb) = @_;
        my $id = ++$self->{serial};
        $self->{hooks}{$id} = $cb;
        return bless [$self->{hooks}, $id], 'Local::Hook';
    }
    sub Local::Hook::remove { delete $_[0][0]{$_[0][1]} }
}

my %apps;
my $selectors = eval { require Future::Selector; 1 };
for my $id (qw(02 04 05 13 18 19 20 21)) {
    next if !$selectors && ($id eq '18' || $id eq '20');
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
    @timers = @events = @queue = @warnings = ();
    $input = undef;
    $late_send = undef;
    $hold = $held;
    $gate = Future->new;
    $conn = bless {}, 'Local::Connection';
    my $type = $id =~ /^(04|18)$/ ? 'websocket' : $id =~ /^(02|20)$/ ? 'http' : 'sse';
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
        my $connection = bless {}, 'Local::Connection';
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
        my $call = $apps{$id}->({type => 'websocket', 'pagi.connection' => bless({}, 'Local::Connection')},
            sub { die 'extra receive' if $reads++; Future->done({type => 'websocket.disconnect'}) },
            sub { die 'unexpected accept' });
        ok $call->is_done, "$id returns without accepting";
    }
};

subtest '13 works with a transport that only reports buffered_amount' => sub {
    my $connection = bless {}, 'Local::Connection';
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

subtest '21 interrupts a long private timer on disconnect' => sub {
    my $app = run_app('21', 0, 'every=300');
    $conn->end;
    ok $timers[-1]->is_cancelled;
    ok $app->is_done;
    is types(), ['sse.start'];
    like $warnings[0], qr/client_closed/;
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

subtest '20 EOF during a tick waits before the final total' => sub {
    plan skip_all => 'requires Future::Selector' unless $selectors;
    my $app = run_app('20', 2);
    tick();
    deliver({type => 'http.request', body => "3\n-1\n", more => 0});
    is scalar @events, 2;
    ok !$app->is_ready && !$gate->is_ready;
    $gate->done;
    ok $app->is_done;
    is [map { $_->{body} } @events[1..$#events]],
        ["tick 1: 0 numbers so far\n", "got 3, total 3\n", "got -1, total 2\n", "done: 2 numbers, total 2\n"];
    is $events[-1]{more}, 0;
    ok !grep { !$_->is_ready } @timers;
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
subtest '21 a broken timer is not a feed outage' => sub {
    my $app = run_app('21', 0, 'n=1&deadline=5');
    $timers[1]->fail("clock failed\n", 'clock', 42);
    is [$app->failure], ["clock failed\n", 'clock', 42], 'pass the original failure to the caller';
    is types(), ['sse.start'], 'no recovery send';
    ok $timers[0]->is_cancelled, 'deadline disarmed';
};

subtest '21 deadline interrupts idle wait' => sub {
    my $app = run_app('21', 0, 'deadline=2');
    $timers[0]->done;
    ok $app->is_done && $timers[1]->is_cancelled;
    is types(), ['sse.start'];
    like $warnings[0], qr/app_abort/;
};
alarm 0;
done_testing;
