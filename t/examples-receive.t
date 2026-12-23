use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;
use Future::AsyncAwait;
use Future::IO;

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

$SIG{ALRM} = sub { die "receive test timed out\n" };
alarm 25;

use lib "$FindBin::Bin/lib";
use ExampleConnection;

{
    package Local::Input;
    use parent -norequire, 'Future';
    use Scalar::Util qw(refaddr);
    our %registrations;
    sub on_ready { ++$registrations{refaddr($_[0])}; shift->SUPER::on_ready(@_) }
    sub registrations { $registrations{refaddr($_[0])} // 0 }
}

my %app;
my $ready = eval { require Future::Ready; 1 };
my $selectors = eval { require Future::Selector; 1 };
for my $id (qw(14 17 18)) {
    next if $id eq '17' && !$ready;
    next if $id eq '18' && !$selectors;
    my ($file) = glob "$FindBin::Bin/../examples/$id-*/app.pl";
    $app{$id} = eval "package Example$id; do \$file" or die "$id: $@ $!";
}

my (@timers, @sent, $conn);
no warnings 'redefine';
local *Future::IO::sleep = sub {
    my $f = Future->new;
    push @timers, $f;
    return $f;
};

sub lifespan {
    my ($handler) = @_;
    my $scope = {type => 'lifespan', state => {}};
    my $stop = Future->new;
    my $start = 1;
    my $run = $handler->($scope, sub {
        return $start-- ? Future->done({type => 'lifespan.startup'}) : $stop;
    }, sub { Future->done });
    return ($run, $stop, $scope->{state});
}

sub tick_viewer {
    my ($state, $path, $gate) = @_;
    my $conn = ExampleConnection->new;
    my @events;
    my $call = $app{14}->({type => 'http', path => $path, state => {%$state},
        'pagi.connection' => $conn}, sub { die "unexpected receive\n" }, sub {
            push @events, $_[0];
            return $gate if $gate && exists $_[0]{body};
            return Future->done;
        });
    return ($conn, $call, \@events);
}

for my $class (qw(TickHub EventHub)) {
    next if $class eq 'EventHub' && !$ready;
    subtest "$class counts idle ticks and lets readers resubscribe immediately" => sub {
        my $hub = $class->new;
        $hub->publish;
        ok !exists $hub->{tick}, 'no Future until a reader asks';

        my $read_twice = async sub {
            my $first = await $hub->next_tick;
            my $second = await $hub->next_tick;
            return ($first, $second);
        };
        my ($a, $b) = ($read_twice->(), $read_twice->());
        $hub->publish;
        ok !$a->is_ready && !$b->is_ready, 'both readers are waiting for a new tick';
        $hub->publish;
        is [$a->get], [2, 3];
        is [$b->get], [2, 3];
    };
}

subtest '14 each viewer owns only its wait for the next tick' => sub {
    @timers = ();
    my ($run, $stop, $state) = lifespan($app{14});
    my ($a, $first, $left) = tick_viewer($state, '/next');
    my ($b, $second, $reply) = tick_viewer($state, '/next');
    my ($c, $stream, $events) = tick_viewer($state, '/stream');

    $a->end;
    ok $first->is_done && !$second->is_ready;
    is $left, [], 'no reply to the departed viewer';
    ok !$state->{ticks}->next_tick->is_ready, 'the shared tick is still pending';

    $timers[0]->done;
    ok $second->is_done;
    is $reply->[1]{body}, '{"tick":1}';
    is $events->[1]{body}, qq({"tick":1}\n);
    is scalar keys %{$b->{hooks}}, 0, 'long poll removed its end callback';
    is scalar keys %{$c->{hooks}}, 1, 'stream subscribed for just the next tick';

    $timers[1]->done;
    is $state->{ticks}->beats, 1;
    $timers[2]->done;
    is $events->[2]{body}, qq({"tick":2}\n);
    $c->end;
    ok $stream->is_done && !$state->{ticks}->next_tick->is_ready;
    is scalar keys %{$c->{hooks}}, 0, 'stream removed its end callback';
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
    ok !grep { !$_->is_ready } @timers;
};

subtest '14 a blocked send stays owned and misses intervening ticks' => sub {
    @timers = ();
    my ($run, $stop, $state) = lifespan($app{14});
    my $gate = Future->new;
    my ($conn, $stream, $events) = tick_viewer($state, '/stream', $gate);
    $timers[0]->done;
    $timers[2]->done;
    is scalar @$events, 2, 'only the start and first send';
    $gate->done;
    $timers[3]->done;
    is $events->[2]{body}, qq({"tick":3}\n);
    $conn->end;
    ok $stream->is_done;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
};

subtest '14 cancelling one request leaves the shared tick alone' => sub {
    my $hub = TickHub->new;
    my $tick = $hub->next_tick;
    my ($conn, $call) = tick_viewer({ ticks => $hub }, '/next');
    $call->cancel;
    ok !$tick->is_ready, 'request cancellation leaves the worker running';
    is $conn->{hooks}, {}, 'private observer removed';
    $hub->publish;
    is $tick->get, 1;
};

subtest '14 a long stream keeps only one end observer' => sub {
    my $hub = TickHub->new;
    my ($conn, $call, $sent) = tick_viewer({ ticks => $hub }, '/stream');
    $hub->publish for 1 .. 1000;
    is scalar keys %{$conn->{hooks}}, 1;
    is scalar @$sent, 1001, 'one start and one send per tick';
    $conn->end;
    ok $call->is_done;
    is $conn->{hooks}, {};
};

subtest '14 a failed timer stops the other timer and fails lifespan' => sub {
    for my $index (0, 1) {
        @timers = ();
        my ($run, $stop) = lifespan($app{14});
        $timers[$index]->fail("timer failed\n", 'timer');
        is [$run->failure], ["timer failed\n", 'timer'];
        ok $timers[1 - $index]->is_cancelled;
    }
};

sub websocket {
    my ($handler, $receive, $send) = @_;
    @timers = @sent = ();
    $conn = ExampleConnection->new;
    my $handshake = 1;
    return $handler->({type => 'websocket', 'pagi.connection' => $conn}, sub {
        if ($handshake) {
            $handshake = 0;
            return Future->done({type => 'websocket.connect'});
        }
        return $receive->();
    }, sub {
        push @sent, $_[0];
        return $send ? $send->($_[0]) : Future->done;
    });
}
sub request { +{type => 'http.request', body => "$_[0]\n", more => $_[1]} }
sub message { +{type => 'websocket.receive', text => $_[0]} }

sub check_websocket_loop {
    my ($name, $handler) = @_;
    subtest "18 $name simultaneous results preserve input and tick, with terminal input first" => sub {
        local *Future::IO::sleep = sub { Future->done };
        my @frames = map { message($_) } qw(one two bye);
        my $call = websocket($handler, sub { Future->done(shift(@frames) // die 'extra read') });
        ok $call->is_done;
        is [map { $_->{text} // $_->{type} } @sent],
            ['websocket.accept', 'you said: ONE', 'server tick #1', 'you said: TWO', 'server tick #2', 'websocket.close'];
    };

    subtest "18 $name one receive and a bounded number of callbacks across 1000 ticks" => sub {
        local %Local::Input::registrations;
        my ($reads, $input) = (0, Local::Input->new);
        my $call = websocket($handler, sub { ++$reads; $input });
        my $initial = $input->registrations;
        ok $initial, 'registered on the original receive';
        for (1..1000) {
            last if $call->is_ready || $input->is_ready;
            $timers[-1]->done;
        }
        is $reads, 1;
        ok !$input->is_ready;
        is scalar @sent, 1001;
        is $input->registrations, $initial, 'no new on_ready per tick';
        $input->done(message('bye')) unless $input->is_ready;
        ok $call->is_done;
        ok $timers[-1]->is_cancelled;
    };
}

check_websocket_loop('bare', $app{18}) if $selectors;

unless ($ready) {
    note 'Skipping 17 and wrapped 18 without Future::Ready';
    done_testing;
    exit;
}

my $wrapped = do {
    package Example18Wrapped;
    do "$FindBin::Bin/../examples/18-bidirectional-websocket/wrapped-receive.pl";
} or die "18 wrapped receive: $@ $!";

check_websocket_loop('wrapped', $wrapped);

subtest '18 retains bye in middleware while a tick is sent' => sub {
    my $audit = Future->new;
    my $reads = 0;
    my $call = websocket($wrapped, async sub {
        ++$reads;
        my $frame = message('bye');
        await $audit;
        return $frame;
    });
    $timers[-1]->done;
    ok !$audit->is_ready;
    is $reads, 1;
    $audit->done unless $audit->is_ready;
    ok $call->is_done;
    is [map { $_->{type} } @sent], [qw(websocket.accept websocket.send websocket.close)];
    ok $timers[-1]->is_cancelled;
};

for my $disconnect (0, 1) {
    subtest "18 receive fails during a held tick send (disconnect=$disconnect)" => sub {
        my ($input, $send) = (Future->new, Future->new);
        my $call = websocket($wrapped, sub { $input }, sub {
            return @sent == 1 ? Future->done : $send;
        });
        $timers[0]->done;
        is scalar @sent, 2, 'tick send started';
        my $error = bless {}, 'Local::ReceiveError';
        $input->fail($error);
        $conn->end if $disconnect;
        ok !$call->is_ready && !$send->is_ready, 'send still owned';
        $send->done unless $send->is_ready;
        ok $call->is_failed, 'receive failure reached the caller';
        is scalar $call->failure, exact_ref($error) if $call->is_failed;
        is scalar @sent, 2, 'no subsequent send';
        ok !grep { !$_->is_ready } @timers;
    };
}

subtest "18 a send error and a late receive error both reach the application" => sub {
    my ($input, $send) = (Future->new, Future->new);
    my $call = websocket($wrapped, sub { $input }, sub { @sent == 1 ? Future->done : $send });
    $timers[0]->done;
    $send->fail("output failed\n");
    ok !$call->is_ready && !$input->is_ready, 'still waiting for receive middleware';
    is warnings { $input->fail("audit failed\n") }, ["audit failed\n"];
    is scalar $call->failure, "output failed\n", 'preserve the original error';
};

subtest "18 a routine write interruption cannot hide a late receive middleware error" => sub {
    my ($input, $send) = (Future->new, Future->new);
    my $call = websocket($wrapped, sub { $input }, sub { @sent == 1 ? Future->done : $send });
    $timers[0]->done;
    $conn->end;
    $send->fail("peer left\n", 'pagi.disconnected', 'client_closed');
    ok !$call->is_ready && !$input->is_ready, 'still owns the receive';
    is warnings { $input->fail("audit failed\n", 'audit.failed', 42) }, [];
    is [$call->failure], ["audit failed\n", 'audit.failed', 42], 'independent audit failure wins';
};

subtest "18 disconnect during the opening send starts no work" => sub {
    my $opening = Future->new;
    my $call = websocket($wrapped, sub { die 'unexpected read' }, sub { $opening });
    $conn->end;
    $opening->done;
    ok $call->is_done;
    is scalar @timers, 0;
};

subtest "18 disconnect during an echo suppresses a simultaneous tick" => sub {
    local *Future::IO::sleep = sub { Future->done };
    my $echo = Future->new;
    my $call = websocket($wrapped, sub {
        return Future->done(message('a'));
    }, sub { @sent == 1 ? Future->done : $echo });
    is scalar @sent, 2;
    is $sent[1]{text}, 'you said: A';
    $conn->end;
    ok !$call->is_ready, 'the first send still belongs to the handler';
    $echo->done;
    ok $call->is_done;
    is scalar @sent, 2, 'no tick after the echo';
};

subtest "18 a tick sees the disconnect before its notification arrives" => sub {
    my $input = Future->new;
    my $call = websocket($wrapped, sub { $input });
    $conn->{gone} = 'client_closed';  # the server queues end notifications
    $timers[0]->done;
    is scalar @sent, 1, 'no tick sent';
    $input->done({type => 'websocket.disconnect', code => 1006});
    ok $call->is_done;
};

subtest "18 the next receive can end the scope before a queued tick" => sub {
    local *Future::IO::sleep = sub { Future->done };
    my $first = 1;
    my $call = websocket($wrapped, sub {
        if ($first) {
            $first = 0;
            return Future->done(message('a'));
        }
        $conn->end;
        return Future->done({type => 'websocket.disconnect', code => 1006});
    });
    ok $call->is_done;
    is scalar @sent, 2, 'only the opening send and the echo';
};

for my $exit (qw(send timer cancel)) {
    subtest "18 releases the receive on $exit" => sub {
        my $input = Future->new;
        my $call = websocket($wrapped, sub { $input }, sub {
            $_[0]{type} eq 'websocket.send' ? Future->fail("send failed\n") : Future->done;
        });
        if ($exit eq 'cancel') { $call->cancel }
        elsif ($exit eq 'timer') { $timers[0]->fail("timer failed\n") }
        else { $timers[0]->done }
        if ($exit eq 'cancel') {
            ok $input->is_cancelled;
            is $conn->{hooks}, {}, 'the cancelled loop releases its end observer';
        }
        else {
            ok !$input->is_ready && !$call->is_ready, 'owned until receive returns';
            ok !$conn->is_connected, 'abort wakes the server read';
            $input->done({type => 'websocket.disconnect', code => 1006, reason => 'app_abort'});
        }
        ok $timers[0]->is_ready;
        if ($exit ne 'cancel') {
            ok $call->is_failed;
            is scalar $call->failure, "$exit failed\n" if $call->is_failed;
        }
    };
}

subtest "18 disconnect while middleware owns a message" => sub {
    my $input = Future->new;
    my $call = websocket($wrapped, sub { $input });
    $conn->end;
    ok !$input->is_ready && !$call->is_ready;
    ok $timers[0]->is_cancelled;
    $input->fail("late audit failure\n");
    is scalar $call->failure, "late audit failure\n";
    is scalar @sent, 1, 'no send after disconnect';
};

subtest '17 a failed ticker stops the shutdown wait and fails lifespan' => sub {
    @timers = ();
    my ($run, $stop) = lifespan($app{17});
    $timers[0]->fail("clock failed\n", 'timer', 42);
    is [$run->failure], ["clock failed\n", 'timer', 42];
    ok $stop->is_cancelled;
};

subtest '17 observes peer loss without taking input away from the reader' => sub {
    @timers = ();
    my ($run, $stop) = lifespan($app{17});
    my ($input, $reads) = (Future->new, 0);
    my $connection = ExampleConnection->new;
    my $call = $app{17}->({type => 'http', 'pagi.connection' => $connection},
        sub { ++$reads; $input }, sub { Future->done });
    is $reads, 1;
    is warnings { $connection->end }, ["Tick stream interrupted: client_closed\n"], 'passive observer fires once';
    $input->fail("lost\n", 'pagi.disconnected', 'client_closed', 'extra');
    is [$call->failure], ["lost\n", 'pagi.disconnected', 'client_closed', 'extra'];
    is $reads, 1;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
    ok $timers[0]->is_cancelled, 'shutdown cancels the pending tick';
};

subtest '17 delivers a disconnect that arrived between a cancelled receive and its retry' => sub {
    @timers = ();
    my ($input, $retry) = (Future->new, Future->new);
    my ($first, $got, $reads);
    my $handler = Example17::with_ticks(async sub {
        my ($scope, $receive) = @_;
        $first = $receive->();
        $first->cancel;
        await $retry;
        $got = await $receive->();
    });
    my ($run, $stop) = lifespan($handler);
    my $call = $handler->({type => 'http', 'pagi.connection' => ExampleConnection->new}, sub { ++$reads; $input }, sub { die 'unexpected send' });
    ok $first->is_cancelled && !$input->is_ready, 'only the caller stopped waiting';
    my $disconnect = {type => 'http.disconnect'};
    $input->done($disconnect);
    $retry->done;
    $timers[-1]->done unless $call->is_ready;
    ok $call->is_done;
    is $got, exact_ref($disconnect), 'the next receive gets the original disconnect';
    is $reads, 1, 'no replacement protocol receive';
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
};

subtest '17 queues simultaneous pairs and cancels an unused receive on exit' => sub {
    @timers = ();
    my ($reads, $ticks) = (0, 0);
    my $idle = Future->new;
    {
        no warnings 'once';
        local *EventHub::next_tick = sub { Future->done(++$ticks) };
        my @got;
        my $handler = Example17::with_ticks(async sub {
            my ($scope, $receive) = @_;
            for my $index (1..3) { push @got, await $receive->() }
        });
        my ($run, $stop) = lifespan($handler);
        my $call = $handler->({type => 'http', 'pagi.connection' => ExampleConnection->new}, sub {
            return $reads++ ? $idle : Future->done(request(3, 1));
        }, sub { die 'unexpected send' });
        is \@got, [request(3, 1), {type => 'tick', count => 1}, {type => 'tick', count => 2}];
        ok $call->is_done && $idle->is_cancelled;
        is [$reads, $ticks], [2, 2];
        $stop->done({type => 'lifespan.shutdown'});
        ok $run->is_done;
        ok !grep { !$_->is_ready } @timers;
        $call->cancel unless $call->is_ready;
    }
};

subtest '17 keeps one receive across 1000 ticks and propagates its failure' => sub {
    @timers = ();
    local %Local::Input::registrations;
    my $idle = Local::Input->new;
    my (@events, $reads);
    my ($run, $stop) = lifespan($app{17});
    my $call = $app{17}->({type => 'http', 'pagi.connection' => ExampleConnection->new}, sub { ++$reads; $idle },
        sub { push @events, $_[0]; Future->done });
    $timers[-1]->done for 1..1000;
    is $reads, 1;
    is $idle->registrations, 1, 'one callback on the pending read';
    is scalar @events, 1001, 'one start and 1000 ticks';
    is [map { $_->{body} } @events[1..3]], [map { qq({"tick":$_}\n) } 1..3];
    my $error = bless {}, 'Local::Failure';
    $idle->fail($error);
    ok $call->is_failed;
    is scalar $call->failure, exact_ref($error) if $call->is_failed;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
};

subtest '17 ending one request leaves the shared tick for the other request' => sub {
    @timers = ();
    my ($run, $stop) = lifespan($app{17});
    my ($a, $b) = (Future->new, Future->new);
    my @sent;
    my $first = $app{17}->({type => 'http', 'pagi.connection' => ExampleConnection->new},
        sub { $a }, sub { Future->done });
    my $second = $app{17}->({type => 'http', 'pagi.connection' => ExampleConnection->new},
        sub { $b }, sub { push @sent, $_[0]; Future->done });
    $a->done({type => 'http.disconnect'});
    ok $first->is_done && !$second->is_ready;
    $timers[-1]->done;
    is $sent[1]{body}, qq({"tick":1}\n);
    $b->done({type => 'http.disconnect'});
    ok $second->is_done;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
};

subtest '17 forwards a tick failure and releases the protocol input' => sub {
    my $idle = Future->new;
    my $tick = Future->new;
    local *EventHub::next_tick = sub { $tick };
    my ($run, $stop) = lifespan($app{17});
    my $call = $app{17}->({type => 'http', 'pagi.connection' => ExampleConnection->new}, sub { $idle }, sub { Future->done });
    $tick->fail("no ticks\n");
    ok $call->is_failed && $idle->is_cancelled;
    is scalar $call->failure, "no ticks\n" if $call->is_failed;
    $stop->done({type => 'lifespan.shutdown'});
    $call->cancel unless $call->is_ready;
};
alarm 0;
done_testing;
