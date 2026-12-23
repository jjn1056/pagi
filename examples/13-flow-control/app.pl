use v5.40;
use Future::AsyncAwait;
use Future::IO;

# Conflation under backpressure with pagi.transport.
#
# Skip readings when the server's output buffer starts filling up. That
# gives the backlog a chance to drain. Readings already queued stay queued.
#
# See PAGI::Cookbook ("Flow Control") and PAGI::Spec::Www ("Transport Flow
# Control"). With a fast client nothing is skipped; throttle the client (see the
# README) to watch the feed conflate.

# Stand-in for a real high-frequency source (market data, a sensor, a metrics
# stream): each reading takes 20ms, padded to ~2KB so a throttled client
# builds a visible backlog within a few seconds.
async sub current_reading {
    await Future::IO->sleep(0.02);
    return scalar(localtime) . ' ' . ('.' x 2000);
}

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'sse';

    await $send->({
        type    => 'sse.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/event-stream' ] ],
    });

    my $conn = $scope->{'pagi.connection'};
    my $transport = $scope->{'pagi.transport'};   # undef if the server can't measure

    my $has_mark = $transport && $transport->can('high_water_mark');
    my ($sent, $skipped) = (0, 0);

    while ($conn->is_connected) {
        my $reading = await current_reading();
        last unless $conn->is_connected;

        # Skip stale readings above half the high mark, or 32 KiB without a mark.
        my $buffered = $transport ? $transport->buffered_amount : 0;
        my $ceiling = $has_mark ? $transport->high_water_mark : undef;
        my $behind = $buffered > ($ceiling // 65_536) / 2;
        if ($behind) {
            $skipped++;
        }
        else {
            $sent++;
            await $send->({ type => 'sse.send', event => 'reading', data => $reading });
        }

        # Log every 50 readings, roughly once a second with a fast client.
        warn sprintf "[%s] sent=%d skipped=%d buffered=%d\n",
            ($behind ? 'CONFLATING' : 'healthy'),
            $sent, $skipped, $buffered
            if ($sent + $skipped) % 50 == 0;
    }
}

\&app;
