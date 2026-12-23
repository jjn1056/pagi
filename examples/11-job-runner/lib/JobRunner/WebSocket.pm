package JobRunner::WebSocket;

use v5.40;

use Future::AsyncAwait;
use JSON::MaybeXS;
use Future;
use Future::Selector;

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

        # Each dashboard owns one input and a bounded backlog. Only the
        # loop below writes to this socket, including command replies.
        my $id = ++$serial;
        my (@updates, $wake, $input);
        add_queue_subscriber($id, sub ($event) {
            if (@updates == 128) {
                @updates = (_snapshot());
            } else {
                push @updates, $event;
            }
            $wake->done if $wake && !$wake->is_ready;
        });

        my $loop = (async sub {
            await _send_json($send, _snapshot());
            my $selector = Future::Selector->new;
            while ($conn->is_connected) {
                $selector->add(data => 'input', f => $input = $receive->()) unless $input;
                unless ($wake) {
                    $wake = @updates ? Future->done : Future->new;
                    $selector->add(data => 'update', f => $wake);
                }
                my %ready = await $selector->select;
                if ($ready{input}) {
                    my $frame = $input->get;
                    undef $input;
                    last if $frame->{type} eq 'websocket.disconnect';
                    my $reply = _command($frame->{text});
                    if ($reply) {
                        @updates = () if $reply->{type} eq 'queue_state';
                        await _send_json($send, $reply);
                    }
                }
                if ($ready{update}) {
                    undef $wake;
                    await _send_json($send, shift @updates) if @updates;
                }
            }
        })->();

        $loop->on_ready(sub {
            remove_queue_subscriber($id);
            $wake->cancel if $wake;
            $input->cancel if $input;  # This app owns the raw server read.
        });
        await $loop;
    };
}

sub _command ($text) {
    return unless defined $text;
    my $msg;
    try { $msg = $JSON->decode($text) }
    catch ($error) { return }
    return unless ref $msg eq 'HASH';

    my $type = $msg->{type} // '';
    return _snapshot() if $type eq 'get_state';
    return { type => 'job_types', job_types => get_job_types() } if $type eq 'get_job_types';
    return { type => 'pong', ts => $msg->{ts} } if $type eq 'ping';
    return { type => 'jobs_cleared_ack', cleared => clear_completed_jobs() }
        if $type eq 'clear_completed';

    if ($type eq 'create_job') {
        my $kind = $msg->{job_type};
        my ($valid, $error, $params) = validate_job_params($kind, $msg->{params});
        return { type => 'error', message => $error } unless $valid;
        return { type => 'job_created_ack', job_id => create_job($kind, $params) };
    }

    if ($type eq 'cancel_job') {
        my $id = $msg->{job_id}
            or return { type => 'error', message => "Missing 'job_id' field" };
        return { type => 'job_cancelled_ack', job_id => $id, success => JSON::MaybeXS::true }
            if cancel_job($id);
        my $job = get_job($id);
        return { type => 'error', message => $job
            ? "Cannot cancel job in status: $job->{status}" : "Job not found: $id" };
    }
    return;
}

sub _snapshot {
    return {
        type      => 'queue_state',
        jobs      => get_all_jobs(),
        stats     => get_queue_stats(),
        worker    => get_worker_stats(),
        job_types => get_job_types(),
    };
}

sub _send_json ($send, $data) {
    return $send->({ type => 'websocket.send', text => $JSON->encode($data) });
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
