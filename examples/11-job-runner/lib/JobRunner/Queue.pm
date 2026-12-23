package JobRunner::Queue;

use v5.40;

use Exporter 'import';
use Future;
use Future::IO;
use Future::Queue 0.52;
use Time::HiRes qw(time);

our @EXPORT_OK = qw(
    create_job get_job get_all_jobs cancel_job
    get_pending_jobs
    open_queue close_queue start_job complete_job fail_job
    update_progress
    add_queue_subscriber remove_queue_subscriber broadcast_queue_event
    add_job_subscriber remove_job_subscriber broadcast_job_event
    get_queue_stats clear_completed_jobs
);

# Job storage
my %jobs;               # job_id => job hashref
my ($queue, $dispatch);
my @submitted;          # IDs submitted during this turn of the loop
my $job_counter = 0;    # Auto-incrementing job ID

# Subscribers for real-time updates
my %queue_subscribers;  # subscriber_id => send_cb (for queue-wide events)
my %job_subscribers;    # job_id => { subscriber_id => send_cb } (for per-job progress)

# Job statuses
use constant {
    STATUS_PENDING   => 'pending',
    STATUS_RUNNING   => 'running',
    STATUS_COMPLETED => 'completed',
    STATUS_FAILED    => 'failed',
    STATUS_CANCELLED => 'cancelled',
};

#
# Job Lifecycle
#

sub create_job ($type, $params //= {}) {
    my $job_id = ++$job_counter;

    my $job = {
        id           => $job_id,
        type         => $type,
        params       => $params,
        status       => STATUS_PENDING,
        progress     => { percent => 0, message => 'Queued' },
        result       => undef,
        error        => undef,
        created_at   => time(),
        started_at   => undef,
        completed_at => undef,
    };

    $jobs{$job_id} = $job;

    # A push can resume a worker immediately. Let the caller finish
    # creating the job and build its pending response first.
    if ($queue) {
        push @submitted, $job_id;
        $dispatch //= Future::IO->sleep(0)->on_done(sub {
            undef $dispatch;
            $queue->push(splice @submitted);
        });
    }

    broadcast_queue_event('job_created', { %$job });

    return $job_id;
}

sub get_job ($job_id) {
    return $jobs{$job_id};
}

sub get_all_jobs {
    return [ map { +{ %$_ } } values %jobs ];
}

sub cancel_job ($job_id) {
    my $job = $jobs{$job_id} or return 0;

    # Can only cancel pending or running jobs
    return 0 if $job->{status} eq STATUS_COMPLETED
             || $job->{status} eq STATUS_FAILED
             || $job->{status} eq STATUS_CANCELLED;

    $job->{status} = STATUS_CANCELLED;
    $job->{completed_at} = time();

    broadcast_queue_event('job_cancelled', { job_id => $job_id });
    broadcast_job_event($job_id, 'cancelled', { job_id => $job_id });

    return 1;
}

#
# Queue Management
#

sub get_pending_jobs {
    return [ sort { $a <=> $b }
        grep { $jobs{$_}{status} eq STATUS_PENDING } keys %jobs ];
}

sub open_queue {
    $queue = Future::Queue->new;
    $queue->push(get_pending_jobs()->@*);
    return $queue;
}

sub close_queue {
    return unless $queue;
    $dispatch->cancel if $dispatch;
    undef $dispatch;
    @submitted = ();
    my $old = $queue;
    undef $queue;
    $old->finish;
}

sub start_job ($job_id) {
    # A queued ID can outlive a cancellation or a dashboard clear.
    my $job = $jobs{$job_id} or return;
    return unless $job->{status} eq STATUS_PENDING;

    $job->{status} = STATUS_RUNNING;
    $job->{started_at} = time();
    $job->{progress} = { percent => 0, message => 'Starting...' };

    broadcast_queue_event('job_started', {
        job_id     => $job_id,
        started_at => $job->{started_at},
    });

    return $job_id;
}

sub complete_job ($job_id, $result) {
    my $job = $jobs{$job_id} or return;

    $job->{status} = STATUS_COMPLETED;
    $job->{result} = $result;
    $job->{completed_at} = time();
    $job->{progress} = { percent => 100, message => 'Complete' };

    my $duration = $job->{completed_at} - ($job->{started_at} // $job->{created_at});

    broadcast_queue_event('job_completed', {
        job_id   => $job_id,
        result   => $result,
        duration => $duration,
    });

    broadcast_job_event($job_id, 'complete', {
        status   => STATUS_COMPLETED,
        result   => $result,
        duration => $duration,
    });
}

sub fail_job ($job_id, $error) {
    my $job = $jobs{$job_id} or return;

    $job->{status} = STATUS_FAILED;
    $job->{error} = $error;
    $job->{completed_at} = time();

    broadcast_queue_event('job_failed', {
        job_id => $job_id,
        error  => $error,
    });

    broadcast_job_event($job_id, 'failed', {
        status => STATUS_FAILED,
        error  => $error,
    });
}

#
# Progress Tracking
#

sub update_progress ($job_id, $percent, $message) {
    my $job = $jobs{$job_id} or return;

    $job->{progress} = {
        percent => $percent,
        message => $message,
    };

    broadcast_queue_event('job_progress', {
        job_id  => $job_id,
        percent => $percent,
        message => $message,
    });

    broadcast_job_event($job_id, 'progress', {
        percent => $percent,
        message => $message,
    });
}

#
# Queue Subscribers (for WebSocket clients watching the queue)
#

sub add_queue_subscriber ($id, $send_cb) {
    $queue_subscribers{$id} = $send_cb;
}

sub remove_queue_subscriber ($id) {
    delete $queue_subscribers{$id};
}

sub broadcast_queue_event ($event_type, $data) {
    for my $id (keys %queue_subscribers) {
        my $send_cb = $queue_subscribers{$id};
        next unless $send_cb;

        try {
            $send_cb->({
                type => $event_type,
                data => $data,
            });
        } catch ($error) {
            # Remove dead subscriber
            delete $queue_subscribers{$id};
        }
    }
}

#
# Job Subscribers (for SSE clients watching specific jobs)
#

sub add_job_subscriber ($job_id, $subscriber_id, $send_cb) {
    $job_subscribers{$job_id} //= {};
    $job_subscribers{$job_id}{$subscriber_id} = $send_cb;
}

sub remove_job_subscriber ($job_id, $subscriber_id) {
    return unless $job_subscribers{$job_id};
    delete $job_subscribers{$job_id}{$subscriber_id};

    # Clean up empty subscriber lists
    delete $job_subscribers{$job_id} unless keys $job_subscribers{$job_id}->%*;
}

sub broadcast_job_event ($job_id, $event_type, $data) {
    my $subs = $job_subscribers{$job_id} or return;

    for my $id (keys %$subs) {
        my $send_cb = $subs->{$id};
        next unless $send_cb;

        try {
            $send_cb->($event_type, $data);
        } catch ($error) {
            delete $subs->{$id};
        }
    }
}

#
# Statistics
#

sub get_queue_stats {
    my %counts = map { $_ => 0 } qw(pending running completed failed cancelled);
    ++$counts{$_->{status}} for values %jobs;
    return { %counts, total => scalar keys %jobs };
}

sub clear_completed_jobs {
    my @to_delete;

    for my $job_id (keys %jobs) {
        my $job = $jobs{$job_id};
        if ($job->{status} eq STATUS_COMPLETED
            || $job->{status} eq STATUS_FAILED
            || $job->{status} eq STATUS_CANCELLED) {
            push @to_delete, $job_id;
        }
    }

    delete $jobs{$_} for @to_delete;

    broadcast_queue_event('jobs_cleared', { count => scalar @to_delete });

    return scalar @to_delete;
}

1;

__END__

# NAME

JobRunner::Queue - Job queue state management

# DESCRIPTION

Centralized in-memory storage for all job state. Handles job lifecycle,
progress tracking, and broadcasting updates to subscribers.

## Job Statuses

- **pending** - In queue, waiting to be picked up
- **running** - Currently executing
- **completed** - Finished successfully
- **failed** - Finished with error
- **cancelled** - Aborted by user
