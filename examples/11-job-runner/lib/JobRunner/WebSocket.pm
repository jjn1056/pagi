package JobRunner::WebSocket;

use v5.40;

use Future::AsyncAwait;
use JSON::MaybeXS;
use Future;

use JobRunner::Queue qw(
    create_job get_job get_all_jobs cancel_job clear_completed_jobs
    get_queue_stats add_queue_subscriber remove_queue_subscriber
);
use JobRunner::Jobs qw(get_job_types validate_job_params);
use JobRunner::Worker qw(get_worker_stats);

my $JSON = JSON::MaybeXS->new->canonical;
my $serial;

sub handler {
    return async sub ($scope, $receive, $send) {
        my $conn = $scope->{'pagi.connection'};
        my $first = await $receive->();
        return unless $first->{type} eq 'websocket.connect';
        await $send->({ type => 'websocket.accept' });
        await $send->({ type => 'websocket.keepalive', interval => 25 });

        # Queue notifications can arrive during a receive. Keep each send
        # until middleware finishes with it, even when the browser leaves.
        my $id = ++$serial;
        my (%pending, $sequence, @errors);
        add_queue_subscriber($id, sub ($event) {
            return unless $conn->is_connected;
            my $key = ++$sequence;
            my $sent = $pending{$key} = _send_json($send, $event);
            $sent->on_ready(sub ($result) {
                delete $pending{$key};
                return unless $result->is_failed;
                # Keep the exception, including its category and details.
                try { $result->get } catch ($e) { push @errors, $e }
                $conn->abort('queue update failed') if $conn->is_connected;
            });
        });

        try {
            await _send_full_state($send);
            while (1) {
                my $event = await $receive->();
                last if $event->{type} eq 'websocket.disconnect';
                await _handle_message($event->{text}, $send) if defined $event->{text};
            }
        } catch ($e) {
            push @errors, $e;
        }
        remove_queue_subscriber($id);
        await Future->wait_all(values %pending) if %pending;
        return unless @errors;

        # Several broadcasts can lose the same peer. Surface an independent
        # failure first, even if the disconnect arrived before it.
        my @other = grep { !($_ isa Future::Exception && $_->category eq 'pagi.disconnected') } @errors;
        die $errors[0] unless @other;
        my $primary = shift @other;
        warn $_ for @other;
        die $primary;
    };
}

async sub _handle_message ($text, $send) {
    my $msg;
    try { $msg = $JSON->decode($text) }
    catch ($error) { return }
    return unless ref $msg eq 'HASH';

    my $type = $msg->{type} // '';

    if ($type eq 'create_job') {
        await _handle_create_job($msg, $send);
    }
    elsif ($type eq 'cancel_job') {
        await _handle_cancel_job($msg, $send);
    }
    elsif ($type eq 'clear_completed') {
        await _handle_clear_completed($send);
    }
    elsif ($type eq 'get_state') {
        await _send_full_state($send);
    }
    elsif ($type eq 'get_job_types') {
        await _send_job_types($send);
    }
    elsif ($type eq 'ping') {
        await _send_json($send, { type => 'pong', ts => $msg->{ts} });
    }
}

async sub _handle_create_job ($msg, $send) {
    my $job_type = $msg->{job_type};
    my $params = $msg->{params} // {};

    unless ($job_type) {
        return await _send_json($send, {
            type    => 'error',
            message => "Missing 'job_type' field",
        });
    }

    # Validate parameters
    my ($valid, $error, $normalized_params) = validate_job_params($job_type, $params);
    unless ($valid) {
        return await _send_json($send, {
            type    => 'error',
            message => $error,
        });
    }

    # Create job (queue will broadcast job_created event)
    my $job_id = create_job($job_type, $normalized_params);

    await _send_json($send, {
        type   => 'job_created_ack',
        job_id => $job_id,
    });
}

async sub _handle_cancel_job ($msg, $send) {
    my $job_id = $msg->{job_id};

    unless ($job_id) {
        return await _send_json($send, {
            type    => 'error',
            message => "Missing 'job_id' field",
        });
    }

    my $success = cancel_job($job_id);

    if ($success) {
        await _send_json($send, {
            type    => 'job_cancelled_ack',
            job_id  => $job_id,
            success => JSON::MaybeXS::true,
        });
    } else {
        my $job = get_job($job_id);
        await _send_json($send, {
            type    => 'error',
            message => $job
                ? "Cannot cancel job in status: $job->{status}"
                : "Job not found: $job_id",
        });
    }
}

async sub _handle_clear_completed ($send) {
    my $count = clear_completed_jobs();
    await _send_json($send, {
        type    => 'jobs_cleared_ack',
        cleared => $count,
    });
}

async sub _send_full_state ($send) {
    await _send_json($send, {
        type      => 'queue_state',
        jobs      => get_all_jobs(),
        stats     => get_queue_stats(),
        worker    => get_worker_stats(),
        job_types => get_job_types(),
    });
}

async sub _send_job_types ($send) {
    await _send_json($send, {
        type      => 'job_types',
        job_types => get_job_types(),
    });
}

async sub _send_json ($send, $data) {
    await $send->({
        type => 'websocket.send',
        text => $JSON->encode($data),
    });
}

1;

__END__

# NAME

JobRunner::WebSocket - Real-time queue management via WebSocket

# DESCRIPTION

Provides real-time queue updates and admin commands via WebSocket.

## Server -> Client Messages

- **queue_state** - Full queue state on connect
- **job_created** - New job added to queue
- **job_started** - Job started executing
- **job_progress** - Job progress update
- **job_completed** - Job completed successfully
- **job_failed** - Job failed
- **job_cancelled** - Job was cancelled
- **jobs_cleared** - Completed jobs cleared

## Client -> Server Messages

- **create_job** - Create new job { job_type, params }
- **cancel_job** - Cancel job { job_id }
- **clear_completed** - Clear completed jobs
- **get_state** - Request full state
- **get_job_types** - Request job types
- **ping** - Optional application ping, answered with a pong
