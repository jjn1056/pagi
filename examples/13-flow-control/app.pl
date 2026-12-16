use strict;
use warnings;
use Future::AsyncAwait;
use Future::IO;

# Conflation under backpressure with pagi.transport.
#
# A high-frequency SSE feed that SKIPS stale readings when the client falls
# behind, so a slow client always receives the freshest one instead of a growing
# backlog of old ones. pagi.transport is the server-side analogue of the
# browser's WebSocket.bufferedAmount.
#
# See PAGI::Cookbook ("Flow Control") and PAGI::Spec::Www ("Transport Flow
# Control"). With a fast client nothing is skipped; throttle the client (see the
# README) to watch the feed conflate.

# Stand-in for a real high-frequency source (market data, a sensor, a metrics
# stream): a fresh reading every 20ms, padded to ~2KB so a throttled client
# builds a visible backlog within a few seconds.
async sub current_reading {
    await Future::IO->sleep(0.02);
    return scalar(localtime) . ' ' . ('.' x 2000);
}

async sub app {
    my ($scope, $receive, $send) = @_;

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

        # Log a summary roughly once a second so you can watch it conflate.
        warn sprintf "[%s] sent=%d skipped=%d buffered=%d\n",
            ($behind ? 'CONFLATING' : 'healthy'),
            $sent, $skipped, $buffered
            if ($sent + $skipped) % 50 == 0;
    }
}

\&app;
