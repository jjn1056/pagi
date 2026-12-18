use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;
use Future::AsyncAwait;
use Future::IO;

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

plan skip_all => 'selector examples require Future::Selector'
    unless eval { require Future::Selector; 1 };

$SIG{ALRM} = sub { die "receive test timed out\n" };
alarm 25;

{
    package Local::Connection;
    sub is_connected { !$_[0]{gone} }
    sub disconnect_reason { $_[0]{gone} }
    sub leave {
        my ($self) = @_;
        return if $self->{gone};
        $self->{gone} = $_[1] // 'client_closed';
        $_->($self->{gone}, undef) for values %{$self->{hooks}};
        $self->{end}->done($self->{gone}) if $self->{end} && !$self->{end}->is_ready;
    }
    sub abort { $_[0]->leave('app_abort') }
    sub end_future {
        my ($self) = @_;
        return Future->done($self->{gone}) if $self->{gone};
        return $self->{end} ||= Future->new;
    }
    sub on_disconnect { shift->on_end(@_) }
    sub on_end {
        my ($self, $cb) = @_;
        my $id = ++$self->{serial};
        $self->{hooks}{$id} = $cb;
        return bless [$self->{hooks}, $id], 'Local::Hook';
    }
    sub Local::Hook::remove { delete $_[0][0]{$_[0][1]} }

    package Local::Input;
    use parent -norequire, 'Future';
    use Scalar::Util qw(refaddr);
    our %registrations;
    sub on_ready { ++$registrations{refaddr($_[0])}; shift->SUPER::on_ready(@_) }
    sub registrations { $registrations{refaddr($_[0])} // 0 }
}

my %app;
for my $id (qw(14 17 18 20)) {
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

sub serve {
    my ($id, $receive, $send) = @_;
    @timers = @sent = ();
    $conn = bless {}, 'Local::Connection';
    my $type = $id == 18 ? 'websocket' : 'http';
    my $handshake = $id == 18;
    return $app{$id}->({type => $type, 'pagi.connection' => $conn}, sub {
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

for my $fail (0, 1) {
    subtest "20 retains the audited 3 until delivery (failure=$fail)" => sub {
        my @upload = (request(3, 1), request(4, 0));
        my $audit = Future->new;
        my $receive = async sub {
            my $event = shift @upload or die 'extra receive';
            await $audit if $event->{more};
            return $event;
        };
        my $call = serve(20, $receive);
        $timers[-1]->done;
        ok !$call->is_ready && !$audit->is_ready, 'the progress tick leaves delivery alone';
        is scalar @upload, 1, '4 still queued';
        my $error = bless {}, 'Local::AuditFailure';
        if ($fail) {
            is warnings { $audit->fail($error) }, [], 'report the receive failure only once';
            ok $call->is_failed;
            is scalar $call->failure, exact_ref($error) if $call->is_failed;
            is scalar @sent, 2, 'no fabricated ending';
        } else {
            $audit->done;
            ok $call->is_done;
            is [map { $_->{body} } @sent[1..$#sent]],
                ["tick 1: 0 numbers so far\n", "got 3, total 3\n", "got 4, total 7\n", "done: 2 numbers, total 7\n"];
        }
        ok !grep { !$_->is_ready } @timers;
    };
}

subtest '18 retains bye in middleware while a tick is sent' => sub {
    my $audit = Future->new;
    my $reads = 0;
    my $call = serve(18, async sub {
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

for my $id (18, 20) {
    for my $disconnect (0, 1) {
        subtest "$id receive fails during a held tick send (disconnect=$disconnect)" => sub {
            my ($input, $send) = (Future->new, Future->new);
            my $call = serve($id, sub { $input }, sub {
                return @sent == 1 ? Future->done : $send;
            });
            $timers[0]->done;
            is scalar @sent, 2, 'tick send started';
            my $error = bless {}, 'Local::ReceiveError';
            $input->fail($error);
            $conn->leave if $disconnect;
            ok !$call->is_ready && !$send->is_ready, 'send still owned';
            $send->done unless $send->is_ready;
            ok $call->is_failed, 'receive failure reached the caller';
            is scalar $call->failure, exact_ref($error) if $call->is_failed;
            is scalar @sent, 2, 'no subsequent send';
            ok !grep { !$_->is_ready } @timers;
        };
    }
}

subtest '20 consumes pending then immediate messages once without restarting the tick' => sub {
    my $first = Future->new;
    my @incoming = ($first, map { Future->done(request($_, $_ < 4)) } 2 .. 4);
    my $call = serve(20, sub { shift @incoming or die 'extra receive' });
    $first->done(request(1, 1));
    ok $call->is_done;
    is [map { $_->{body} } @sent[1..$#sent]],
        ["got 1, total 1\n", "got 2, total 3\n", "got 3, total 6\n", "got 4, total 10\n", "done: 4 numbers, total 10\n"];
    is scalar @timers, 1;
    ok $timers[0]->is_cancelled;
};

subtest '18 simultaneous results preserve input and tick, with terminal input first' => sub {
    local *Future::IO::sleep = sub { Future->done };
    my @frames = map { message($_) } qw(one two bye);
    my $call = serve(18, sub { Future->done(shift(@frames) // die 'extra read') });
    ok $call->is_done;
    is [map { $_->{text} // $_->{type} } @sent],
        ['websocket.accept', 'you said: ONE', 'server tick #1', 'you said: TWO', 'server tick #2', 'websocket.close'];
};

for my $id (18, 20) {
    subtest "$id a send error and a late receive error both reach the application" => sub {
        my ($input, $send) = (Future->new, Future->new);
        my $call = serve($id, sub { $input }, sub { @sent == 1 ? Future->done : $send });
        $timers[0]->done;
        $send->fail("output failed\n");
        ok !$call->is_ready && !$input->is_ready, 'still waiting for receive middleware';
        is warnings { $input->fail("audit failed\n") }, ["audit failed\n"];
        is scalar $call->failure, "output failed\n", 'preserve the original error';
    };

    subtest "$id a routine write interruption cannot hide a late receive middleware error" => sub {
        my ($input, $send) = (Future->new, Future->new);
        my $call = serve($id, sub { $input }, sub { @sent == 1 ? Future->done : $send });
        $timers[0]->done;
        $conn->leave;
        $send->fail("peer left\n", 'pagi.disconnected', 'client_closed');
        ok !$call->is_ready && !$input->is_ready, 'still owns the receive';
        is warnings { $input->fail("audit failed\n", 'audit.failed', 42) }, [];
        is [$call->failure], ["audit failed\n", 'audit.failed', 42], 'independent audit failure wins';
    };

    subtest "$id disconnect during the opening send starts no work" => sub {
        my $opening = Future->new;
        my $call = serve($id, sub { die 'unexpected read' }, sub { $opening });
        $conn->leave;
        $opening->done;
        ok $call->is_done;
        is scalar @timers, 0;
    };

    subtest "$id disconnect during an echo suppresses a simultaneous tick" => sub {
        local *Future::IO::sleep = sub { Future->done };
        my $echo = Future->new;
        my $call = serve($id, sub {
            return Future->done($id == 18 ? message('a') : request("1\n2", 0));
        }, sub { @sent == 1 ? Future->done : $echo });
        is scalar @sent, 2;
        is $sent[1]{text} // $sent[1]{body}, $id == 18 ? 'you said: A' : "got 1, total 1\n";
        $conn->leave;
        ok !$call->is_ready, 'the first send still belongs to the handler';
        $echo->done;
        ok $call->is_done;
        is scalar @sent, 2, 'no tick, second echo or summary';
    };

    subtest "$id a tick sees the disconnect before its notification arrives" => sub {
        my $input = Future->new;
        my $call = serve($id, sub { $input });
        $conn->{gone} = 'client_closed';  # the server queues end notifications
        $timers[0]->done;
        is scalar @sent, 1, 'no tick sent';
        if ($id == 18) {
            $input->done({type => 'websocket.disconnect', code => 1006});
            ok $call->is_done;
        } else {
            $input->fail("peer left\n", 'pagi.disconnected', 'client_closed');
            is [$call->failure], ["peer left\n", 'pagi.disconnected', 'client_closed'];
        }
    };

    subtest "$id the next receive can end the scope before a queued tick" => sub {
        local *Future::IO::sleep = sub { Future->done };
        my $first = 1;
        my $call = serve($id, sub {
            if ($first) {
                $first = 0;
                return Future->done($id == 18 ? message('a') : request(1, 1));
            }
            $conn->leave;
            return Future->done({type => 'websocket.disconnect', code => 1006}) if $id == 18;
            return Future->fail("peer left\n", 'pagi.disconnected', 'client_closed');
        });
        if ($id == 18) { ok $call->is_done }
        else { is [$call->failure], ["peer left\n", 'pagi.disconnected', 'client_closed'] }
        is scalar @sent, 2, 'only the opening send and the echo';
    };
}

subtest 'one receive and a bounded number of callbacks across 1000 ticks' => sub {
    local %Local::Input::registrations;
    my ($reads, $input) = (0, Local::Input->new);
    my $call = serve(20, sub { ++$reads; $input });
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
    $input->done(request(4, 0)) unless $input->is_ready;
    ok $call->is_done;
    ok $timers[-1]->is_cancelled;
};

for my $exit (qw(send timer cancel)) {
    subtest "20 releases the receive on $exit" => sub {
        my $input = Future->new;
        my $call = serve(20, sub { $input }, sub {
            $_[0]{more} ? Future->fail("send failed\n") : Future->done;
        });
        if ($exit eq 'cancel') { $call->cancel }
        elsif ($exit eq 'timer') { $timers[0]->fail("timer failed\n") }
        else { $timers[0]->done }
        if ($exit eq 'cancel') {
            ok $input->is_cancelled;
            ok $conn->{end}->is_cancelled, 'the cancelled loop releases its end observer';
        }
        else {
            ok !$input->is_ready && !$call->is_ready, 'owned until receive returns';
            ok !$conn->is_connected, 'abort wakes the server read';
            $input->fail("aborted\n", 'pagi.disconnected', 'app_abort');
        }
        ok $timers[0]->is_ready;
        if ($exit ne 'cancel') {
            ok $call->is_failed;
            is scalar $call->failure, "$exit failed\n" if $call->is_failed;
        }
    };
}

for my $id (18, 20) {
    subtest "$id disconnect while middleware owns a message" => sub {
        my $input = Future->new;
        my $call = serve($id, sub { $input });
        $conn->leave;
        ok !$input->is_ready && !$call->is_ready;
        ok $timers[0]->is_cancelled;
        $input->fail("late audit failure\n");
        is scalar $call->failure, "late audit failure\n";
        is scalar @sent, 1, 'no send after disconnect';
    };
}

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

subtest '14 waits for a tick without reading the request body' => sub {
    @timers = ();
    my ($run, $stop, $state) = lifespan($app{14});
    my $connection = bless {}, 'Local::Connection';
    my @events;
    my $call = $app{14}->({type => 'http', path => '/stream', state => $state,
        'pagi.connection' => $connection}, sub { die "unexpected receive\n" },
        sub { push @events, $_[0]; Future->done });
    $timers[0]->done;
    is $events[1]{body}, qq({"tick":1}\n);
    $timers[1]->done;
    is $state->{ticks}->beats, 1;
    $connection->leave;
    ok $call->is_done && !keys %{$state->{ticks}{waiters}};
    is scalar keys %{$connection->{hooks}}, 0, 'tick hook retired';
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
    ok !grep { !$_->is_ready } @timers;
};

subtest '17 observes peer loss without taking input away from the reader' => sub {
    @timers = ();
    my ($run, $stop) = lifespan($app{17});
    my ($input, $reads) = (Future->new, 0);
    my $connection = bless {}, 'Local::Connection';
    my $call = $app{17}->({type => 'http', 'pagi.connection' => $connection},
        sub { ++$reads; $input }, sub { Future->done });
    is $reads, 1;
    is warnings { $connection->leave }, ["Tick stream interrupted: client_closed\n"], 'passive observer fires once';
    $input->fail("lost\n", 'pagi.disconnected', 'client_closed', 'extra');
    is [$call->failure], ["lost\n", 'pagi.disconnected', 'client_closed', 'extra'];
    is $reads, 1;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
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
    my $call = $handler->({type => 'http', 'pagi.connection' => bless({}, 'Local::Connection')}, sub { ++$reads; $input }, sub { die 'unexpected send' });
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
        my $call = $handler->({type => 'http', 'pagi.connection' => bless({}, 'Local::Connection')}, sub {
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

subtest '17 alternates real events and propagates the original input failure' => sub {
    @timers = ();
    local %Local::Input::registrations;
    my $idle = Local::Input->new;
    my (@events, $reads);
    my ($run, $stop) = lifespan($app{17});
    my $call = $app{17}->({type => 'http', 'pagi.connection' => bless({}, 'Local::Connection')}, sub { ++$reads; $idle },
        sub { push @events, $_[0]; Future->done });
    my $registered = $idle->registrations;
    $timers[-1]->done for 1..3;
    is $reads, 1;
    is $idle->registrations, $registered;
    is [map { $_->{body} } @events[1..3]], [map { qq({"tick":$_}\n) } 1..3];
    my $error = bless {}, 'Local::Failure';
    $idle->fail($error);
    ok $call->is_failed;
    is scalar $call->failure, exact_ref($error) if $call->is_failed;
    $stop->done({type => 'lifespan.shutdown'});
    ok $run->is_done;
};

subtest '17 forwards a tick failure and releases the protocol input' => sub {
    my $idle = Future->new;
    my $tick = Future->new;
    local *EventHub::next_tick = sub { $tick };
    my ($run, $stop) = lifespan($app{17});
    my $call = $app{17}->({type => 'http', 'pagi.connection' => bless({}, 'Local::Connection')}, sub { $idle }, sub { Future->done });
    $tick->fail("no ticks\n");
    ok $call->is_failed && $idle->is_cancelled;
    is scalar $call->failure, "no ticks\n" if $call->is_failed;
    $stop->done({type => 'lifespan.shutdown'});
    $call->cancel unless $call->is_ready;
};
alarm 0;
done_testing;
