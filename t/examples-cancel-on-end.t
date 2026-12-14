use strict;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use FindBin;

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
        my $active = delete $self->{active} or return;
        $active->[0]->cancel;
        $active->[1]->done;
    }
    sub cancel_on_end {
        my ($self, $factory) = @_;
        return Future->done if $self->{gone};
        my $work = $factory->();
        my $call = Future->new;
        $self->{active} = [$work, $call];
        $work->on_ready(sub {
            delete $self->{active};
            $_[0]->on_ready($call) unless $_[0]->is_cancelled;
        });
        $call->on_cancel(sub { $work->cancel });
        return $call;
    }
}

my %apps;
my $selectors = $] >= 5.026 && eval { require Future::Selector; Future::Selector->VERSION(0.05); 1 };
for my $id (qw(02 04 05 13 18 20 21)) {
    next if !$selectors && ($id eq '18' || $id eq '20');
    my ($file) = glob "$FindBin::Bin/../examples/$id-*/app.pl";
    $apps{$id} = eval "package Example$id; do \$file" or die "$id: $@ $!";
}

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
    $hold = $held;
    $gate = Future->new;
    $conn = bless {}, 'Local::Connection';
    my $type = $id =~ /^(04|18)$/ ? 'websocket' : $id =~ /^(02|20)$/ ? 'http' : 'sse';
    deliver({type => 'websocket.connect'}) if $type eq 'websocket';
    return $apps{$id}->({type => $type, 'pagi.connection' => $conn, query_string => $query},
        sub { @queue ? Future->done(shift @queue) : ($input = Future->new) },
        sub {
            push @events, $_[0];
            return $hold && @events == $hold ? $gate : Future->done;
        });
}
sub types { [map { $_->{type} } @events] }
sub tick { $timers[-1]->done }

subtest '02 owns a wrapped data send and rechecks before trailers' => sub {
    my $app = run_app('02', 2);
    is types(), [qw(http.response.start http.response.body)], 'first chunk without a request event';
    ok !$input, 'no request body read';
    $conn->end;
    ok !$app->is_ready && !$gate->is_ready;
    $gate->fail("audit failed\n");
    is scalar $app->failure, "audit failed\n";
    is types(), [qw(http.response.start http.response.body)];
    $app = run_app('02', 5);
    tick(); tick();
    $conn->end;
    $gate->done;
    ok $app->is_done;
    is scalar @events, 5, 'no trailers';
    like $warnings[0], qr/Client left early/ if @warnings;
    $app = run_app('02');
    tick(); tick();
    ok $app->is_done;
    is $events[-1]{type}, 'http.response.trailers';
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

subtest '05 cancels only its idle timer' => sub {
    my $app = run_app('05');
    tick();
    $conn->end;
    ok $timers[-1]->is_cancelled;
    ok $app->is_done;
    is types(), [qw(sse.start sse.send)];
    $app = run_app('05', 2);
    tick();
    $conn->end;
    ok !$app->is_ready;
    $gate->fail("late\n");
    is scalar $app->failure, "late\n";
    is types(), [qw(sse.start sse.send)];
};

subtest '13 stops the next reading without consuming SSE input' => sub {
    my $app = run_app('13');
    tick();
    is types(), [qw(sse.start sse.send)];
    ok !$input, 'no receive for disconnect detection';
    $conn->end;
    ok $timers[-1]->is_cancelled;
    ok $app->is_done;
};

subtest '18 input across a held tick and one owner of Close' => sub {
    plan skip_all => 'requires Perl 5.26 and Future::Selector 0.05' unless $selectors;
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
    plan skip_all => 'requires Perl 5.26 and Future::Selector 0.05' unless $selectors;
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
subtest '21 deadline interrupts idle wait' => sub {
    my $app = run_app('21', 0, 'deadline=2');
    $timers[0]->done;
    ok $app->is_done && $timers[1]->is_cancelled;
    is types(), ['sse.start'];
    like $warnings[0], qr/app_abort/;
};
alarm 0;
done_testing;
