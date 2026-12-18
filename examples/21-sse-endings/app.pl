use v5.40;
use Future;
use Future::AsyncAwait;
use Future::IO;

# Only the next tick is disposable. Query parameters pick a case:
#
#   /?n=3                  a feed of three ticks, then sse.close
#   /                      an endless feed: ends when the client or server does
#   /?n=5&fail=2           the feed's source dies at tick 2
#   /?every=300            a quiet feed: disconnect during the five-minute wait
#   /?size=65536&every=0   big events, as fast as they go (a client that stops reading)
#   /?deadline=2           our own limit: give up after 2 seconds

sub query ($scope) {
    return map { split /=/, $_, 2 } split /&/, ($scope->{query_string} // '');
}

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'sse';
    my $conn = $scope->{'pagi.connection'};
    my %q = query($scope);

    await $send->({ type => 'sse.start', status => 200 });

    # Our own deadline: abort ends the scope, like any other end.
    my $deadline = $q{deadline}
        ? Future::IO->sleep($q{deadline})->on_done(sub { $conn->abort("gave up after $q{deadline}s") })
        : undef;

    my $feed = send_ticks($conn, $send, \%q);
    $feed->on_ready(sub { $deadline->cancel unless $deadline->is_ready }) if $deadline;
    await $feed;
}

# Stand in for a feed that returns a Future for each reading.
sub read_tick ($number, $fail_at) {
    return Future->fail("feed source failed at tick $number\n", 'feed.unavailable')
        if $fail_at && $number == $fail_at;
    return Future->done($number);
}

async sub send_ticks ($conn, $send, $q) {
    # Only the private timer can be abandoned. Always await an in-flight send.
    my $wait;
    $conn->on_end(sub { $wait->cancel if $wait && !$wait->is_ready });

    my $ticks = 0;
    my $source_failed;
    while ($conn->is_connected && (!$q->{n} || $ticks < $q->{n})) {
        $wait = Future::IO->sleep($q->{every} // 0.5);
        try { await $wait }
        catch ($error) {
            last if $wait->is_cancelled && !$conn->is_connected;
            die $error;
        }
        last unless $conn->is_connected;

        my $next = await read_tick($ticks + 1, $q->{fail})->catch(
            'feed.unavailable' => async sub ($message, @) {
                warn "feed failed after $ticks ticks: $message";
                $source_failed = 1;
                await $send->({ type => 'sse.send', event => 'error', data => 'feed unavailable' });
                return;
            },
        );
        last if $source_failed;
        $ticks = $next;
        await $send->({
            type  => 'sse.send',
            event => 'tick',
            data  => $q->{size} ? 'x' x $q->{size} : $ticks,
        });
    }

    if ($conn->is_connected) {
        await $send->({ type => 'sse.close' });
        warn "feed completed: $ticks ticks\n" unless $source_failed;
    }
    else {
        my $why = $conn->disconnect_reason;
        my $detail = $conn->disconnect_detail;
        $why .= " ($detail)" if defined $detail;
        warn "feed ended after $ticks ticks: $why\n";
    }
}

\&app;
