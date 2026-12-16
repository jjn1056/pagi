use v5.26;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::Selector;

async sub app {
    my ($scope, $receive, $send) = @_;
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';
    my $conn = $scope->{'pagi.connection'};

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    return unless $conn->is_connected;
    my ($total, $count, $buffer) = (0, 0, '');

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

            # EOF takes precedence if a timer is ready in the same batch.
            if ($ready{input}) {
                my $received = $input;
                undef $input;
                my $event = $received->get;
                return 0 if $event->{type} eq 'http.disconnect';
                $buffer .= $event->{body} // '';
                while ($conn->is_connected && $buffer =~ s/\A\s*(-?\d+)\s*\n//) {
                    my $number = $1;
                    $total += $number;
                    ++$count;
                    await $send->({ type => 'http.response.body', body => "got $number, total $total\n", more => 1 });
                }
                return 1 unless $event->{more};
                last unless $conn->is_connected;
                $selector->add(data => 'input', f => $read->());
            }

            if ($ready{tick} && $conn->is_connected) {
                ++$n;
                await $send->({ type => 'http.response.body', body => "tick $n: $count numbers so far\n", more => 1 });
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
    my $eof;
    my $ok = eval { $eof = await $loop; 1 };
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
    return unless $eof && $conn->is_connected;
    await $send->({ type => 'http.response.body', body => "done: $count numbers, total $total\n", more => 0 });
}

\&app;
