use v5.26;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    my $conn = $scope->{'pagi.connection'};

    my $event = await $receive->();
    return unless $event->{type} eq 'websocket.connect';    # or the client left during the handshake
    await $send->({ type => 'websocket.accept' });

    return unless $conn->is_connected;

    # Select on a signal so we still own the receive if a send fails.
    my ($input, $tick);
    my $read = sub {
        $input = $receive->();
        my $ready = $input->new;
        $input->on_ready(sub { $ready->done });
        return $ready;
    };
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        my $n = 0;
        $selector->add(data => 'end', f => $conn->end_future);
        $selector->add(data => 'input', f => $read->());
        $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));

        while ($conn->is_connected) {
            my %ready = await $selector->select;
            last unless $conn->is_connected;

            if ($ready{input}) {
                my $received = $input;
                undef $input;
                my $frame = $received->get;
                return if $frame->{type} eq 'websocket.disconnect';
                if (defined $frame->{text}) {
                    return 1 if $frame->{text} eq 'bye';
                    await $send->({ type => 'websocket.send', text => "you said: \U$frame->{text}" });
                }
                last unless $conn->is_connected;
                $selector->add(data => 'input', f => $read->());
            }

            if ($ready{tick} && $conn->is_connected) {
                ++$n;
                await $send->({ type => 'websocket.send', text => "server tick #$n" });
                last unless $conn->is_connected;
                $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));
            }
        }
        return 0;
    })->();

    # The timer is private. A receive wrapper may still owe work.
    $loop->on_cancel(sub {
        $tick->cancel if $tick && !$tick->is_ready;
        $input->cancel if $input && !$input->is_ready;
    });
    my $close;
    my $ok = eval { $close = await $loop; 1 };
    my $error = $@;
    $tick->cancel if $tick && !$tick->is_ready;
    if ($input) {
        # An output error may leave a server read parked. Abort wakes it.
        $conn->abort('output failed') if !$ok && $conn->is_connected && !$input->is_ready;
        my $read_ok = eval { await $input; 1 };
        if (!$read_ok) {
            my $read_error = $@;
            die $read_error if $ok;
            warn $read_error;
        }
    }
    die $error unless $ok;
    return unless $close && $conn->is_connected;
    await $send->({ type => 'websocket.close', code => 1000 });
}

\&app;
