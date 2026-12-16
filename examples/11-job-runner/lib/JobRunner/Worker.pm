package JobRunner::Worker;

use v5.40;

use Exporter 'import';
use Future;
use Future::AsyncAwait;
use Future::IO;

use JobRunner::Queue qw(
    get_job pop_next_job update_progress
    complete_job fail_job
    broadcast_queue_event
);
use JobRunner::Jobs qw(execute_job);

our @EXPORT_OK = qw(
    start_worker stop_worker get_worker_stats
);

# Worker state
my $worker_tick;            # the running tick loop's Future
my $concurrency = 3;        # Default max concurrent jobs
my %running;                # job ID => work still owned by this worker
my $total_processed = 0;    # Total jobs completed
my $is_running = 0;

#
# Worker Control
#

sub start_worker ($max_concurrent //= 3) {
    return if $is_running;

    $concurrency = $max_concurrent;
    $is_running = 1;

    $worker_tick = (async sub {
        while ($is_running) {
            _check_queue();
            await Future::IO->sleep(0.1);
        }
    })->();

    $worker_tick->on_fail(sub ($error, @) {
        warn "[worker] tick loop stopped: $error";
    });

    return 1;
}

async sub stop_worker {
    $is_running = 0;
    $worker_tick->cancel if $worker_tick && !$worker_tick->is_ready;
    undef $worker_tick;

    # The poll is disposable. Let jobs already in progress settle.
    await Future->wait_all(values %running) if %running;
}

sub get_worker_stats {
    return {
        active    => scalar keys %running,
        capacity  => $concurrency,
        processed => $total_processed,
        is_running => $is_running,
    };
}

sub _broadcast_worker_stats {
    broadcast_queue_event('worker_stats', get_worker_stats());
}

#
# Internal Functions
#

sub _check_queue {
    return if keys(%running) >= $concurrency;
    my $job_id = pop_next_job() or return;
    my $job = get_job($job_id);
    my $cancelled = sub { $job->{status} eq 'cancelled' };
    my $progress = sub ($percent, $message) {
        update_progress($job_id, $percent, $message) unless $cancelled->();
    };
    my $work = $running{$job_id} = execute_job($job, $progress, $cancelled);
    _broadcast_worker_stats();
    $work->on_done(sub ($result) {
        complete_job($job_id, $result) unless $cancelled->();
    })->on_fail(sub ($error, @) {
        fail_job($job_id, "$error") unless $cancelled->();
    })->on_ready(sub {
        delete $running{$job_id};
        $total_processed++;
        _broadcast_worker_stats();
    });
}

1;

__END__

# NAME

JobRunner::Worker - Async job execution engine

# DESCRIPTION

Polls the job queue and executes jobs asynchronously up to a configurable
concurrency limit.

## Usage

```perl
use JobRunner::Worker qw(start_worker stop_worker get_worker_stats);

# Start worker with max 3 concurrent jobs
start_worker(3);

# Get worker status
my $stats = get_worker_stats();
# { active => 2, capacity => 3, processed => 15, is_running => 1 }

# Stop worker (wait for current jobs to finish)
await stop_worker();
```
