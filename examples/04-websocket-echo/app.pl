use strict;
use warnings;
use Future::AsyncAwait;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'websocket';
    my $conn = $scope->{'pagi.connection'};

    my $event = await $receive->();
    return unless $event->{type} eq 'websocket.connect';    # or the client left during the handshake
    await $send->({ type => 'websocket.accept' });

    while ($conn->is_connected) {
        my $frame = await $receive->();
        last if $frame->{type} eq 'websocket.disconnect' || !$conn->is_connected;

        if (($frame->{text} // '') eq 'bye') {
            await $send->({ type => 'websocket.close', code => 1000 });
            warn "session ended: we said goodbye\n";
            return;
        }
        my %payload = defined $frame->{text} ? (text => $frame->{text}) : (bytes => $frame->{bytes});
        await $send->({ type => 'websocket.send', %payload });
    }

    my $reason = $conn->disconnect_reason;
    warn defined $reason ? "session ended: $reason\n"
                         : "client closed: code " . ($conn->close_code // 'none') . "\n";
}

\&app;
