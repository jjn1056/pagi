use strict;
use warnings;
use Future::AsyncAwait;
use Future::IO;

# Only the next tick is disposable. Query parameters pick a case:
#
#   /?n=3                  a feed of three ticks, then sse.close
#   /                      an endless feed: ends when the client or server does
#   /?n=5&fail=2           the feed's source dies at tick 2
#   /?every=3              a quiet feed: one tick every 3s (server idle timeout)
#   /?size=65536&every=0   big events, as fast as they go (a client that stops reading)
#   /?deadline=2           our own limit: give up after 2 seconds

sub query {
    my ($scope) = @_;
    return map { split /=/, $_, 2 } split /&/, ($scope->{query_string} // '');
}

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'sse';
    my $conn = $scope->{'pagi.connection'};
    my %q    = query($scope);

    await $send->({ type => 'sse.start', status => 200 });

    # Our own deadline: abort ends the scope, like any other end.
    my $deadline = $q{deadline}
        ? Future::IO->sleep($q{deadline})->on_done(sub { $conn->abort("gave up after $q{deadline}s") })
        : undef;

    my $ticks = 0;

    my $ok = eval {
        my $source_failed;
        while ($conn->is_connected && (!$q{n} || $ticks < $q{n})) {
            my $tick = eval {
                await $conn->cancel_on_end(async sub {
                    await Future::IO->sleep($q{every} // 0.5);
                    my $next = $ticks + 1;
                    die "feed source failed at tick $next\n" if $q{fail} && $next == $q{fail};
                    return $next;
                });
            };
            if ($@) {
                warn "feed failed after $ticks ticks: $@";
                $source_failed = 1;
                await $send->({ type => 'sse.send', event => 'error', data => 'feed unavailable' })
                    if $conn->is_connected;
                last;
            }
            last unless $conn->is_connected;
            $ticks = $tick;
            await $send->({ type => 'sse.send', event => 'tick',
                            data => $q{size} ? 'x' x $q{size} : $ticks });
        }
        if ($conn->is_connected) {
            await $send->({ type => 'sse.close' });
            warn "feed completed: $ticks ticks\n" unless $source_failed;
        } else {
            my $why = $conn->disconnect_reason;
            $why .= " ($_)" for grep { defined } $conn->disconnect_detail;
            warn "feed ended after $ticks ticks: $why\n";
        }
        1;
    };
    my $error = $@;
    $deadline->cancel if $deadline && !$deadline->is_ready;
    die $error unless $ok;
}

\&app;
