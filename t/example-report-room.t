use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use JSON::PP qw(decode_json);

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

plan skip_all => 'example needs the IO::Async backend for waitpid'
    unless eval { require Future::IO::Impl::IOAsync; 1 };

{
    package Local::Connection;
    sub new { bless { hooks => {} }, shift }
    sub is_connected { !$_[0]{gone} }
    sub on_end {
        my ($self, $cb) = @_;
        my $id = ++$self->{serial};
        $self->{hooks}{$id} = $cb;
        return bless [$self->{hooks}, $id], 'Local::Hook';
    }
    sub Local::Hook::remove { delete $_[0][0]{$_[0][1]} }
    sub end {
        my ($self) = @_;
        $self->{gone} = 1;
        $_->() for values %{delete $self->{hooks}};
    }
}

my $app = do './examples/22-report-room/app.pl' or die $@ || $!;
my ($ledger, $timer);
no warnings qw(redefine once);
local *Batch::run_ledger = sub { $ledger = Future->new };
local *Future::IO::sleep = sub { $timer = Future->new };

sub request {
    my ($method, $path, $expected) = @_;
    my @sent;
    $app->({type => 'http', method => $method, path => $path,
            'pagi.connection' => Local::Connection->new},
        sub { die 'unexpected receive' }, sub { push @sent, $_[0]; Future->done })->get;
    is $sent[0]{status}, $expected, "$method $path";
    return decode_json($sent[-1]{body});
}

sub viewer {
    my ($path, $gate) = @_;
    my $conn = Local::Connection->new;
    my @sent;
    my $call = $app->({type => 'sse', method => 'GET', path => $path,
                       'pagi.connection' => $conn},
        sub { die 'unexpected receive' }, sub {
            my ($event) = @_;
            push @sent, $event;
            return $gate if $gate && ($event->{event} // '') eq 'result';
            return Future->done;
        });
    return ($call, $conn, \@sent);
}

subtest 'one disconnect, one deadline and one successful empty result' => sub {
    my $id = request('POST', '/run/empty', 202)->{id};
    is request('POST', '/run/fail', 409)->{id}, $id, 'busy worker keeps the job';
    my ($a, $left, $silent) = viewer("/watch/$id/short");
    my $unused_timer = $timer;
    my ($b, $impatient, $early) = viewer("/watch/$id/short");
    my ($c, $patient, $full) = viewer("/watch/$id");
    is request('GET', '/state', 200)->{waiting}, 3;
    $left->end;
    ok $a->is_done && $unused_timer->is_cancelled, 'only A stopped';
    is [map { $_->{type} } @$silent], [qw(sse.start sse.send)], 'no late send or close';
    $timer->done;
    ok $b->is_done && !$c->is_ready && !$ledger->is_ready;
    is $early->[-2]{event}, 'withdrawn';
    is scalar keys %{$impatient->{hooks}}, 0, 'deadline removed the callback';
    is request('GET', '/state', 200)->{waiting}, 1;
    like warnings { $ledger->done({rows => []}) }, [qr/committed, 0 matches/];
    ok $c->is_done;
    is $full->[-2]{event}, 'result';
    is decode_json($full->[-2]{data}), [];
    is $full->[-1]{type}, 'sse.close';
    is request('GET', '/state', 200)->{waiting}, 0;
    my ($late, undef, $again) = viewer("/watch/$id/short");
    ok $late->is_done;
    is $again->[-2]{event}, 'result', 'rejoin after commit';
};

subtest 'a middleware send can fail after disconnect' => sub {
    my $id = request('POST', '/run/sales', 202)->{id};
    my $gate = Future->new;
    my ($call, $conn, $sent) = viewer("/watch/$id/short", $gate);
    like warnings { $ledger->done({rows => [{ticket => 101}]}) }, [qr/committed/];
    ok $timer->is_cancelled, 'work beat the private deadline';
    $conn->end;
    ok !$gate->is_ready && !$call->is_ready, 'still owns send';
    $gate->fail("late audit failure\n");
    like scalar $call->failure, qr/late audit failure/;
    is $sent->[-1]{event}, 'result', 'no synthetic close';
};

subtest 'a lost POST reply does not cancel the accepted batch' => sub {
    my $gate = Future->new;
    my $conn = Local::Connection->new;
    my $call = $app->({type => 'http', method => 'POST', path => '/run/sales',
                       'pagi.connection' => $conn},
        sub { die 'unexpected receive' },
        sub { $_[0]{type} eq 'http.response.start' ? Future->done : $gate });
    $conn->end;
    $gate->fail("peer left\n", 'pagi.disconnected', 'client_closed');
    is [$call->failure], ["peer left\n", 'pagi.disconnected', 'client_closed'];
    ok !$ledger->is_ready, 'the worker still has a transaction';
    like warnings { $ledger->done({rows => [{ticket => 101}]}) }, [qr/committed/];
    is request('GET', '/state', 200)->{status}, 'committed';
};

subtest 'the worker observes rollback after everyone leaves' => sub {
    my $id = request('POST', '/run/fail', 202)->{id};
    my ($call, $conn) = viewer("/watch/$id");
    $conn->end;
    ok $call->is_done && !$ledger->is_ready;
    like warnings { $ledger->done({rolled_back => 1}) }, [qr/rolled back/];
    is request('GET', '/state', 200)->{status}, 'rolled_back';
    my ($late, undef, $sent) = viewer("/watch/$id");
    ok $late->is_done;
    is [@{$sent->[-2]}{qw(event data)}], ['failed', 'rolled_back'];
};

subtest 'shutdown joins an unobserved worker even if the child fails' => sub {
    request('POST', '/run/sales', 202);
    my @incoming = qw(lifespan.startup lifespan.shutdown);
    my @sent;
    my $shutdown = $app->({type => 'lifespan', state => {}},
        sub { Future->done({type => shift @incoming}) },
        sub { push @sent, $_[0]{type}; Future->done });
    is \@sent, ['lifespan.startup.complete'];
    ok !$shutdown->is_ready;
    like warnings { $ledger->fail("pipe failed\n") }, [qr/pipe failed/];
    ok $shutdown->is_done;
    is $sent[-1], 'lifespan.shutdown.complete';
};

done_testing;
