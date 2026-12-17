use v5.40;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    my $conn = $scope->{'pagi.connection'};

    my $event = await $receive->();
    return unless $event->{type} eq 'websocket.connect';    # or the client left during the handshake
    await $send->({ type => 'websocket.accept' });

    my $end = $conn->end_future;
    my ($input, $tick);
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        $selector->add(data => 'end', f => $end);
        my %ready;
        my $n = 0;

        while ($conn->is_connected) {
            unless ($input) {
                $input = $receive->();
                # Let the loop or cleanup collect the receive's result exactly once.
                my $signal = $input->new;
                $input->on_ready(sub { $signal->done });
                $selector->add(data => 'input', f => $signal);
            }
            $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1)) unless $tick;

            # Handle one event per turn, input first when both are ready.
            %ready = await $selector->select unless %ready;
            last unless $conn->is_connected;

            if (delete $ready{input}) {
                my $received = $input;
                undef $input;
                my $frame = $received->get;
                return if $frame->{type} eq 'websocket.disconnect';
                if (defined $frame->{text}) {
                    return 1 if $frame->{text} eq 'bye';
                    await $send->({ type => 'websocket.send', text => "you said: \U$frame->{text}" });
                }
            }
            elsif (delete $ready{tick}) {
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
