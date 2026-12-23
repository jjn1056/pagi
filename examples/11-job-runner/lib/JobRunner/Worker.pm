package JobRunner::Worker;

use v5.40;

use Exporter 'import';
use Future;
use Future::AsyncAwait;

use JobRunner::Queue qw(
    get_job open_queue close_queue start_job update_progress
    complete_job fail_job broadcast_queue_event
);
use JobRunner::Jobs qw(execute_job);

our @EXPORT_OK = qw(start_worker stop_worker get_worker_stats);

my @workers;
my $concurrency = 3;
my $active = 0;
my $processed = 0;
my $running = 0;

sub start_worker ($limit //= 3) {
    return if $running;
    $concurrency = $limit;
    $running = 1;
    my $queue = open_queue();
    @workers = map { _worker($queue) } 1 .. $limit;
    return 1;
}

async sub stop_worker {
    $running = 0;
    # Finish wakes idle readers. Busy workers keep their jobs and exit
    # before taking another ID, even when the queue still has items.
    close_queue();
    await Future->wait_all(@workers)->without_cancel;
    $_->get for @workers;
    @workers = ();
}

sub get_worker_stats {
    return {
        active     => $active,
        capacity   => $concurrency,
        processed  => $processed,
        is_running => $running,
    };
}

async sub _worker ($queue) {
    while ($running) {
        my $id = await $queue->shift;
        last unless defined $id;
        next unless start_job($id);

        my $job = get_job($id);
        my $cancelled = sub { $job->{status} eq 'cancelled' };
        my $progress = sub ($percent, $message) {
            update_progress($id, $percent, $message) unless $cancelled->();
        };

        ++$active;
        try {
            my $work = execute_job($job, $progress, $cancelled);
            broadcast_queue_event('worker_stats', get_worker_stats());
            my $result = await $work;
            complete_job($id, $result) unless $cancelled->();
        } catch ($error) {
            fail_job($id, "$error") unless $cancelled->();
        }
        --$active;
        ++$processed;
        broadcast_queue_event('worker_stats', get_worker_stats());
    }
}

1;

__END__

# NAME

JobRunner::Worker - Async job execution engine

# DESCRIPTION

Each worker waits for an ID on the shared Future::Queue. Shutdown wakes
idle workers and waits for active jobs to finish.

## Usage

```perl
use JobRunner::Worker qw(start_worker stop_worker get_worker_stats);

start_worker(3);
my $stats = get_worker_stats();
await stop_worker();
```
