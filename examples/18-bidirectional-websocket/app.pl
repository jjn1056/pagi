use v5.26;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector 0.05;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    my $conn = $scope->{'pagi.connection'};

    my $event = await $receive->();
    return unless $event->{type} eq 'websocket.connect';    # or the client left during the handshake
    await $send->({ type => 'websocket.accept' });

    return unless $conn->is_connected;

    my ($input, $tick);
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        my $n = 0;
        $selector->add(data => 'input', f => $input = $receive->());
        $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));

        while ($conn->is_connected) {
            my %ready = await $selector->select;
            last unless $conn->is_connected;

            if ($ready{input}) {
                my $frame = $input->get;
                return if $frame->{type} eq 'websocket.disconnect';
                if (defined $frame->{text}) {
                    return 1 if $frame->{text} eq 'bye';
                    await $send->({ type => 'websocket.send', text => "you said: \U$frame->{text}" });
                }
                last unless $conn->is_connected;
                $selector->add(data => 'input', f => $input = $receive->());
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

    # The loop owns both waits. Release them on success, failure or cancellation.
    $loop->on_ready(sub {
        $input->cancel if $input && !$input->is_ready;
        $tick->cancel if $tick && !$tick->is_ready;
    });
    my $bye = await $loop;
    # Input may have failed during the last send, before the peer left.
    $input->get if $input && $input->is_failed;
    await $send->({ type => 'websocket.close', code => 1000 }) if $bye && $conn->is_connected;
}

\&app;
