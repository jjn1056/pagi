use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;
use Future::IO;
use lib "$FindBin::Bin/../examples/11-job-runner/lib";

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

plan skip_all => 'job runner needs JSON::MaybeXS' unless eval { require JSON::MaybeXS; 1 };
require JobRunner::Queue;
my $app = do "$FindBin::Bin/../examples/11-job-runner/app.pl" or die $@ || $!;

{
    package Local::Connection;
    sub is_connected { !$_[0]{gone} }
    sub on_end { $_[0]{wake} = $_[1]; bless [$_[0]], 'Local::Registration' }
    sub Local::Registration::remove { delete $_[0][0]{wake} }
    sub abort {
        my ($self) = @_;
        $self->{gone} = 1;
        my $wake = delete $self->{wake};
        $wake->() if $wake;
    }
}

subtest 'an incomplete upload cannot enqueue a job' => sub {
    my @request = (
        {type => 'http.request', body => '{"job_type":"countdown"}', more => 1},

    );
    my @sent;
    my $call = $app->({type => 'http', method => 'POST', path => '/api/jobs'},
        sub { @request ? Future->done(shift @request) : Future->fail("gone\n", 'pagi.disconnected', 'client_closed') },
        sub { push @sent, $_[0]; Future->done });
    is [($call->failure)[1,2]], ['pagi.disconnected', 'client_closed'];
    is JobRunner::Queue::get_all_jobs(), [];
    is \@sent, [];
};

subtest 'shutdown stops polling and waits for work that already started' => sub {
    my ($poll, $delay) = (Future->new, Future->new);
    no warnings 'redefine';
    local *Future::IO::sleep = sub { $_[1] == 0.1 ? $poll : $delay };
    my $id = JobRunner::Queue::create_job('countdown', {seconds => 1});
    JobRunner::Worker::start_worker(1);
    is JobRunner::Worker::get_worker_stats()->{active}, 1;
    JobRunner::Queue::cancel_job($id);
    my $shutdown = JobRunner::Worker::stop_worker();
    ok $poll->is_cancelled, 'no more polls';
    ok !$shutdown->is_ready && !$delay->is_ready, 'the active job still owns its delay';
    $delay->done;
    ok $shutdown->is_done;
    is JobRunner::Worker::get_worker_stats()->{active}, 0;
    is JobRunner::Queue::get_job($id)->{status}, 'cancelled', 'finishing the last delay cannot undo cancellation';
};

subtest 'disconnect wakes an idle job viewer' => sub {
    my $id = JobRunner::Queue::create_job('countdown', {});
    my $conn = bless {}, 'Local::Connection';
    my @sent;
    my $call = $app->({type => 'sse', path => "/api/jobs/$id/progress", 'pagi.connection' => $conn},
        sub { die 'unexpected read' }, sub { push @sent, $_[0]{event} // $_[0]{type}; Future->done });
    ok !$call->is_ready;
    $conn->abort;
    ok $call->is_done, 'no need to wait for another update';
    JobRunner::Queue::update_progress($id, 50, 'halfway');
    is \@sent, [qw(sse.start status)], 'no sends after disconnect';
};

for my $leave (0, 1) {
    subtest "SSE waits for an outstanding progress send (disconnect=$leave)" => sub {
        my $id = JobRunner::Queue::create_job('countdown', {});
        my $conn = bless {}, 'Local::Connection';
        my $gate = Future->new;
        my @sent;
        my $call = $app->({type => 'sse', path => "/api/jobs/$id/progress", 'pagi.connection' => $conn},
            sub { die 'unexpected read' }, sub {
                push @sent, $_[0]{event} // $_[0]{type};
                return $gate if $sent[-1] eq 'progress';
                return Future->done;
            });
        JobRunner::Queue::update_progress($id, 50, 'halfway');
        $conn->abort if $leave;
        JobRunner::Queue::complete_job($id, {});
        ok !$call->is_ready && !$gate->is_ready;
        is \@sent, [qw(sse.start status progress)];
        if ($leave) {
            $gate->fail("late send failure\n");
            is scalar $call->failure, "late send failure\n" if $call->is_failed;
            ok $call->is_failed;
            is \@sent, [qw(sse.start status progress)];
        } else {
            $gate->done;
            ok $call->is_done;
            is \@sent, [qw(sse.start status progress complete sse.close)];
        }
        ok !$conn->{wake}, 'no stale listener';
    };
}

subtest 'WebSocket uses server keepalive and awaits broadcasts' => sub {
    my $conn = bless {}, 'Local::Connection';
    my ($input, $audit) = (Future->new, Future->new);
    my @sent;
    my $first = 1;
    my $call = $app->({type => 'websocket', 'pagi.connection' => $conn},
        sub { $first-- ? Future->done({type => 'websocket.connect'}) : $input },
        sub {
            push @sent, $_[0];
            return $audit if ($_[0]{text} // '') =~ /job_created/;
            return Future->done;
        });
    is $sent[1], {type => 'websocket.keepalive', interval => 25};
    JobRunner::Queue::create_job('echo', {message => "\x{03bb}"});
    like $sent[-1]{text}, qr/\x{03bb}/;
    $conn->abort;
    $input->done({type => 'websocket.disconnect'});
    ok !$call->is_ready && !$audit->is_ready, 'the middleware still owns work';
    my @failure = ("broadcast audit failed\n", 'audit', 'storage', 42);
    $audit->fail(@failure);
    ok $call->is_failed;
    is [$call->failure], \@failure if $call->is_failed;
    my $count = @sent;
    JobRunner::Queue::create_job('echo', {});
    is scalar @sent, $count, 'subscriber removed';
};

subtest 'two overlapping broadcasts keep an audit failure visible after peer loss' => sub {
    my $conn = bless {}, 'Local::Connection';
    my ($input, $write, $audit) = (Future->new, Future->new, Future->new);
    my @updates = ($write, $audit);
    my $first = 1;
    my $call = $app->({type => 'websocket', 'pagi.connection' => $conn},
        sub { $first-- ? Future->done({type => 'websocket.connect'}) : $input },
        sub {
            return shift @updates if ($_[0]{text} // '') =~ /job_created/;
            return Future->done;
        });
    JobRunner::Queue::create_job('echo', {}) for 1..2;
    $conn->abort;
    $input->done({type => 'websocket.disconnect', code => 1006});
    $write->fail("peer left\n", 'pagi.disconnected', 'client_closed');
    ok !$call->is_ready, 'the second broadcast is still in middleware';
    $audit->fail("audit failed\n", 'audit', 37);
    is [$call->failure], ["audit failed\n", 'audit', 37];
};

done_testing;
