use v5.40;
use Future::AsyncAwait;
use Future::IO;
use Future::Ready qw(select_ready);

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    my $conn = $scope->{'pagi.connection'};

    my $event = await $receive->();
    return unless $event->{type} eq 'websocket.connect';    # or the client left during the handshake
    await $send->({ type => 'websocket.accept' });

    my $end = $conn->end_future;
    my ($input, $tick);
    my $loop = (async sub {
        my @ready;
        my $n = 0;
        while ($conn->is_connected) {
            $input //= $receive->();
            $tick //= Future::IO->sleep(1);
            # Keep the entire batch. An echo can suspend before we send the tick.
            @ready = await select_ready($input, $tick, $end) unless @ready;
            last unless $conn->is_connected;
            my $event = shift @ready;
            if ($event == $input) {
                undef $input;
                my $frame = $event->get;
                return if $frame->{type} eq 'websocket.disconnect';
                if (defined $frame->{text}) {
                    return 1 if $frame->{text} eq 'bye';
                    await $send->({ type => 'websocket.send', text => "you said: \U$frame->{text}" });
                }
            }
            elsif ($event == $tick) {
                $tick->get;
                undef $tick;
                ++$n;
                await $send->({ type => 'websocket.send', text => "server tick #$n" });
            }
        }
        return 0;
    })->();

    # Only cancelling the handler cancels a receive still in middleware.
    $loop->on_cancel(sub { $input->cancel if $input });
    $loop->on_ready(sub {
        $end->cancel;
        $tick->cancel if $tick;
    });

    my $close;
    try {
        $close = await $loop;
    } catch ($error) {
        if ($input) {
            # A send and a read can fail together. Keep an independent
            # middleware failure visible even when the peer has left.
            $conn->abort('output failed') if $conn->is_connected && !$input->is_ready;
            try { await $input }
            catch ($read_error) {
                die $read_error if $error isa Future::Exception
                    && $error->category eq 'pagi.disconnected';
                warn $read_error unless $read_error isa Future::Exception
                    && $read_error->category eq 'pagi.disconnected';
            }
        }
        die $error;
    }
    await $input if $input;
    await $send->({ type => 'websocket.close', code => 1000 }) if $close;
}

\&app;
