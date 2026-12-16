package JobRunner::SSE;

use strict;
use warnings;

use Future::AsyncAwait;
use Future;
use JSON::MaybeXS;

use JobRunner::Queue qw(
    get_job add_job_subscriber remove_job_subscriber
);

my $JSON = JSON::MaybeXS->new->canonical;
my $serial;

sub handler {
    return async sub {
        my ($scope, $receive, $send) = @_;
        my $conn = $scope->{'pagi.connection'};
        my ($job_id) = $scope->{path} =~ m{^/api/jobs/(\d+)/progress$};
        return await _refuse($send, 400, 'Invalid job ID') unless $job_id;
        my $job = get_job($job_id);
        return await _refuse($send, 404, 'Job not found') unless $job;

        # Start SSE stream
        await $send->({
            type    => 'sse.start',
            status  => 200,
            headers => [
                ['cache-control', 'no-cache'],
                ['x-accel-buffering', 'no'],
            ],
        });

        return unless $conn->is_connected;
        await _send_job_status($send, $job);
        return unless $conn->is_connected;

        if ($job->{status} =~ /^(completed|failed|cancelled)$/) {
            await _send_final_event($send, $job);
        }
        else {
            await _follow($conn, $send, $job_id);
        }
        await $send->({ type => 'sse.close', reason => "job_$job->{status}" })
            if $conn->is_connected;
    };
}

# Before sse.start a refusal is an ordinary HTTP response.
async sub _refuse {
    my ($send, $status, $message) = @_;
    await $send->({
        type => 'http.response.start', status => $status,
        headers => [['content-type', 'text/plain']],
    });
    await $send->({ type => 'http.response.body', body => $message });
}

async sub _follow {
    my ($conn, $send, $job_id) = @_;
    my $id = ++$serial;
    # A job emits a finite run of progress updates and one final event.
    # Only this handler sends. A disconnect wakes an idle reader.
    my @updates;
    my $ready = Future->new;
    my $wake = sub { $ready->done unless $ready->is_ready };
    my $registration = $conn->on_end($wake);
    add_job_subscriber($job_id, $id, sub {
        push @updates, [@_];
        $wake->();
    });

    my $ok = eval {
        while ($conn->is_connected) {
            unless (@updates) {
                await $ready;
                $ready = Future->new;
                next;
            }
            my ($event, $data) = @{ shift @updates };
            await $send->({ type => 'sse.send', event => $event, data => $JSON->encode($data) });
            last unless $event eq 'progress';
        }
        1;
    };
    my $error = $@;
    remove_job_subscriber($job_id, $id);
    $registration->remove;
    die $error unless $ok;
}

async sub _send_job_status {
    my ($send, $job) = @_;

    await $send->({
        type  => 'sse.send',
        event => 'status',
        data  => $JSON->encode({
            id         => $job->{id},
            type       => $job->{type},
            status     => $job->{status},
            progress   => $job->{progress},
            started_at => $job->{started_at},
        }),
    });
}

async sub _send_final_event {
    my ($send, $job) = @_;

    my $event_type = $job->{status};
    my $data = { status => $job->{status} };

    if ($job->{status} eq 'completed') {
        $event_type = 'complete';
        $data->{result} = $job->{result};
        $data->{duration} = $job->{completed_at} - ($job->{started_at} // $job->{created_at});
    }
    elsif ($job->{status} eq 'failed') {
        $data->{error} = $job->{error};
    }

    await $send->({
        type  => 'sse.send',
        event => $event_type,
        data  => $JSON->encode($data),
    });
}

1;

__END__

# NAME

JobRunner::SSE - Server-Sent Events for job progress streaming

# DESCRIPTION

Provides real-time progress streaming for individual jobs via SSE.

## Endpoint

GET /api/jobs/:id/progress

## Events

- **status** - Initial job status on connection
- **progress** - Progress update { percent, message }
- **complete** - Job completed successfully { status, result, duration }
- **failed** - Job failed { status, error }
- **cancelled** - Job was cancelled { status }
