use v5.26;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector 0.05;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';
    my $conn = $scope->{'pagi.connection'};

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    my ($total, $count, $buffer) = (0, 0, '');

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

            # EOF takes precedence if a timer is ready in the same batch.
            if ($ready{input}) {
                my $event = $input->get;
                return 0 if $event->{type} eq 'http.disconnect';
                $buffer .= $event->{body} // '';
                while ($conn->is_connected && $buffer =~ s/\A\s*(-?\d+)\s*\n//) {
                    my $number = $1;
                    $total += $number;
                    ++$count;
                    await $send->({ type => 'http.response.body', body => "got $number, total $total\n", more => 1 });
                }
                last unless $event->{more} && $conn->is_connected;
                $selector->add(data => 'input', f => $input = $receive->());
            }

            if ($ready{tick} && $conn->is_connected) {
                ++$n;
                await $send->({ type => 'http.response.body', body => "tick $n: $count numbers so far\n", more => 1 });
                last unless $conn->is_connected;
                $selector->add(data => 'tick', f => $tick = Future::IO->sleep(1));
            }
        }
        return 1;
    })->();

    # The loop owns both waits. Release them on success, failure or cancellation.
    $loop->on_ready(sub {
        $input->cancel if $input && !$input->is_ready;
        $tick->cancel if $tick && !$tick->is_ready;
    });

    return unless await $loop;
    # Input may have failed during the last send, before the peer left.
    $input->get if $input && $input->is_failed;
    unless ($conn->is_connected) {
        warn "running total stopped after $count numbers: " . $conn->disconnect_reason . "\n";
        return;
    }
    await $send->({ type => 'http.response.body', body => "done: $count numbers, total $total\n", more => 0 });
}

\&app;
