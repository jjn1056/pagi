use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;
use Future::IO;
use JSON::PP qw(decode_json);
use Scalar::Util qw(weaken);
use lib "$FindBin::Bin/../examples/11-job-runner/lib";

plan skip_all => 'examples use Perl 5.40' if $] < 5.040;

plan skip_all => 'job runner needs JSON::MaybeXS' unless eval { require JSON::MaybeXS; 1 };
plan skip_all => 'job runner needs Future::Selector' unless eval { require Future::Selector; 1 };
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

for my $failure (qw(none startup shutdown)) {
    subtest "worker lifespan (failure=$failure)" => sub {
        my ($shutdown, $stopped) = (Future->new, Future->new);
        my @reads = (Future->done({type => 'lifespan.startup'}), $shutdown);
        my @sent;
        no warnings qw(redefine once);
        local *main::start_worker = sub {
            die "start failed\n" if $failure eq 'startup';
        };
        local *main::stop_worker = sub { $stopped };
        local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /^\[lifespan\]/ };
        my $run = $app->({type => 'lifespan'}, sub { shift @reads or die 'extra receive' },
            sub { push @sent, $_[0]; Future->done });
        if ($failure eq 'startup') {
            is \@sent, [{type => 'lifespan.startup.failed', message => "start failed\n"}];
            ok $run->is_done && @reads == 1;
            return;
        }
        is \@sent, [{type => 'lifespan.startup.complete'}];
        ok !$run->is_ready;
        $shutdown->done({type => 'lifespan.shutdown'});
        is \@reads, [];
        ok !$run->is_ready && @sent == 1, 'no acknowledgement until workers stop';
        if ($failure eq 'shutdown') {
            $stopped->fail("stop failed\n");
            is $sent[1], {type => 'lifespan.shutdown.failed', message => "stop failed\n"};
        } else {
            $stopped->done;
            is $sent[1], {type => 'lifespan.shutdown.complete'};
        }
        ok $run->is_done && @sent == 2;
    };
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

subtest 'dispatch fills idle slots in order and shutdown joins only active jobs' => sub {
    my (@timers, @delays, @started, @sent);
    no warnings 'redefine';
    local *Future::IO::sleep = sub {
        my $f = Future->new;
        if ($_[1] == 1) { push @delays, $f }
        else { push @timers, [$_[1], $f] }
        return $f;
    };
    JobRunner::Queue::add_queue_subscriber('starts', sub {
        push @started, $_[0]{data}{job_id} if $_[0]{type} eq 'job_started';
    });
    JobRunner::Worker::start_worker(2);
    is scalar @timers, 0, 'idle workers need no recurring timer';
    $app->({type => 'http', method => 'POST', path => '/api/jobs'},
        sub { Future->done({type => 'http.request', body => '{"job_type":"countdown","params":{"seconds":1}}'}) },
        sub { push @sent, $_[0]; Future->done })->get;
    my $reply = decode_json($sent[-1]{body});
    is $reply->{status}, 'pending', 'the worker cannot run inside submission';
    my ($a, $b, $c, $d, $e) = ($reply->{id}, map {
        JobRunner::Queue::create_job('countdown', {seconds => 1})
    } 1 .. 4);
    JobRunner::Queue::cancel_job($c);
    JobRunner::Queue::clear_completed_jobs();
    is [map { $_->[0] } @timers], [0], 'one handoff for this burst';
    (shift @timers)->[1]->done if @timers;
    is \@started, [$a, $b], 'fills both slots';
    return unless @delays == 2;
    is JobRunner::Queue::get_pending_jobs(), [$d, $e];
    is JobRunner::Queue::get_queue_stats()->{pending}, 2;
    $delays[0]->fail("clock failed\n");
    is JobRunner::Queue::get_job($a)->{status}, 'failed';
    is \@started, [$a, $b, $d], 'the next worker skips the cleared job';
    JobRunner::Queue::cancel_job($b);
    my $shutdown = JobRunner::Worker::stop_worker();
    ok !$shutdown->is_ready && !$delays[1]->is_ready, 'the active job still owns its delay';
    $delays[1]->done;
    ok !$shutdown->is_ready, 'the other job is still running';
    $delays[2]->done;
    ok $shutdown->is_done;
    is JobRunner::Worker::get_worker_stats()->{active}, 0;
    is JobRunner::Queue::get_job($b)->{status}, 'cancelled', 'completion cannot undo cancellation';
    is JobRunner::Queue::get_job($d)->{status}, 'completed';
    is JobRunner::Queue::get_pending_jobs(), [$e], 'no more starts during shutdown';
    JobRunner::Worker::start_worker(2);
    is \@started, [$a, $b, $d, $e], 'restart picks up the remaining job once';
    $delays[3]->done;
    ok JobRunner::Worker::stop_worker()->is_done, 'idle readers wake on shutdown';
    is scalar @timers, 0;
    JobRunner::Queue::remove_queue_subscriber('starts');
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

subtest 'cancelling an idle viewer releases its connection' => sub {
    my $id = JobRunner::Queue::create_job('countdown', {});
    my $conn = bless {}, 'Local::Connection';
    my @sent;
    my $call = $app->({type => 'sse', path => "/api/jobs/$id/progress", 'pagi.connection' => $conn},
        sub { die 'unexpected read' }, sub { push @sent, $_[0]{event} // $_[0]{type}; Future->done });
    is \@sent, [qw(sse.start status)];
    ok $conn->{wake} && !$call->is_ready, 'viewer is subscribed';

    my $weak = $conn;
    weaken($weak);
    $call->cancel;
    ok !exists $conn->{wake}, 'removed the end registration';
    $conn->abort;
    undef $call;
    undef $conn;
    ok !defined $weak, 'the job no longer retains this viewer';
    is JobRunner::Queue::get_job($id)->{status}, 'pending';
};

subtest 'two viewers drain their own ordered updates at different speeds' => sub {
    my $id = JobRunner::Queue::create_job('countdown', {});
    my $gate = Future->new;
    my (@sent, @viewers);
    for my $n (0, 1) {
        my $conn = bless {}, 'Local::Connection';
        push @viewers, $app->({type => 'sse', path => "/api/jobs/$id/progress", 'pagi.connection' => $conn},
            sub { die 'unexpected read' }, sub {
                return Future->done unless ($_[0]{event} // '') eq 'progress';
                push @{$sent[$n]}, decode_json($_[0]{data})->{percent};
                return $n ? Future->done : $gate;
            });
    }
    JobRunner::Queue::update_progress($id, $_, 'working') for 10, 50, 90;
    JobRunner::Queue::complete_job($id, {});
    is \@sent, [[10], [10, 50, 90]];
    ok !$viewers[0]->is_ready && $viewers[1]->is_done;
    $gate->done;
    ok $viewers[0]->is_done;
    is $sent[0], [10, 50, 90];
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
            $gate->fail("late send failure\n", 'audit', 37);
            is [$call->failure], ["late send failure\n", 'audit', 37] if $call->is_failed;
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

subtest 'load the three dashboard assets once, before serving requests' => sub {
    require File::Temp;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    mkdir "$dir/js" or die $!;
    mkdir "$dir/css" or die $!;
    my @files = qw(index.html js/app.js css/style.css);
    for my $file (@files) {
        open my $fh, '>:raw', "$dir/$file" or die $!;
        print $fh "fixture $file";
    }
    my $http = JobRunner::HTTP::handler($dir);
    for my $file (@files) {
        unlink "$dir/$file" or die $!;
        my @events;
        my $path = $file eq 'index.html' ? '/' : "/$file";
        $http->({method => 'GET', path => $path}, sub { die 'unexpected read' },
            sub { push @events, $_[0]; Future->done })->get;
        is $events[0]{status}, 200;
        ok $events[1]{body} eq "fixture $file", "$file came from the startup copy";
    }
};

subtest 'only the job collection accepts submissions' => sub {
    my $post = sub {
        my ($path, $body) = @_;
        my @sent;
        $app->({type => 'http', method => 'POST', path => $path},
            sub { Future->done({type => 'http.request', body => $body}) },
            sub { push @sent, $_[0]; Future->done })->get;
        return $sent[0]{status};
    };
    is $post->('/api/jobs/0', '{"job_type":"echo"}'), 404;
    is $post->('/api/jobs', '{"job_type":"echo","params":[]}'), 400;
};

sub dashboard {
    my ($write) = @_;
    my $conn = bless {}, 'Local::Connection';
    my $input;
    my $app_call = $app->({type => 'websocket', path => '/ws/queue', 'pagi.connection' => $conn},
        sub {
            return $input = Future->done({type => 'websocket.connect'}) unless $input;
            return $input = Future->new;
        },
        sub {
            return Future->done unless $_[0]{type} eq 'websocket.send';
            return $write->(JSON::PP->new->decode($_[0]{text}));
        });
    return ($app_call, sub { $input->done($_[0]) }, $conn);
}

subtest 'a slow dashboard refreshes from a snapshot without holding up another dashboard' => sub {
    my $gate = Future->new;
    my (@slow, @fast);
    my ($a, $in_a) = dashboard(sub {
        push @slow, $_[0];
        return @slow == 2 ? $gate : Future->done;
    });
    my ($b, $in_b) = dashboard(sub { push @fast, $_[0]{type}; Future->done });
    my $id = JobRunner::Queue::create_job('echo', {});
    JobRunner::Queue::update_progress($id, $_ % 100, "update $_") for 1..999;
    is scalar @slow, 2, 'one snapshot and just one outstanding send';
    is scalar @fast, 1001, 'fast viewer receives every notification';
    $gate->done;
    ok @slow <= 130, 'at most 128 updates waiting behind the blocked send';
    is $slow[2]{type}, 'queue_state', 'overflow replaces stale updates with a snapshot';
    my ($job) = grep { $_->{id} == $id } @{$slow[2]{jobs} || []};
    my $latest = $slow[-1]{type} eq 'queue_state' ? $job->{progress} : $slow[-1]{data};
    is $latest->{message}, 'update 999';
    $in_a->({type => 'websocket.disconnect'});
    $in_b->({type => 'websocket.disconnect'});
    ok $a->is_done && $b->is_done;
};

subtest 'command replies share the writer and survive a backlog' => sub {
    my $gate = Future->new;
    my @sent;
    my ($call, $input) = dashboard(sub {
        push @sent, $_[0];
        return @sent == 2 ? $gate : Future->done;
    });
    JobRunner::Queue::create_job('echo', {});
    $input->({type => 'websocket.receive', text => '{"type":"ping","ts":42}'});
    is scalar @sent, 2, 'the command waits for the pending write';
    $gate->done;
    is $sent[2], {type => 'pong', ts => 42};
    $input->({type => 'websocket.receive', text => '{"type":"create_job","job_type":"echo"}'});
    my ($ack) = grep { $_->{type} eq 'job_created_ack' } @sent;
    ok $ack && JobRunner::Queue::get_job($ack->{job_id});
    $input->({type => 'websocket.disconnect'});
    ok $call->is_done;
};

subtest 'a requested snapshot supersedes queued older changes' => sub {
    my $gate = Future->new;
    my @sent;
    my ($call, $input) = dashboard(sub {
        push @sent, $_[0];
        return @sent == 2 ? $gate : Future->done;
    });
    my $id = JobRunner::Queue::create_job('echo', {});
    JobRunner::Queue::update_progress($id, $_, 'working') for 10, 20;
    $input->({type => 'websocket.receive', text => '{"type":"get_state"}'});
    $gate->done;
    is [map { $_->{type} } @sent], [qw(queue_state job_created queue_state)];
    JobRunner::Queue::update_progress($id, 30, 'working');
    is $sent[-1]{data}{percent}, 30;
    $input->({type => 'websocket.disconnect'});
    ok $call->is_done;
};

subtest 'a failed send reaches the caller and drops unsent updates' => sub {
    my $gate = Future->new;
    my $sent = 0;
    my ($call, $input, $conn) = dashboard(sub { ++$sent == 2 ? $gate : Future->done });
    JobRunner::Queue::create_job('echo', {}) for 1..2;
    $conn->abort;
    $input->({type => 'websocket.disconnect', code => 1006});
    ok !$call->is_ready;
    $gate->fail("audit failed\n", 'audit', 37);
    is [$call->failure], ["audit failed\n", 'audit', 37];
    is $sent, 2, 'the second update never entered middleware';
};

done_testing;
