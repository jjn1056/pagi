use v5.40;
use Future::AsyncAwait;
use Math::BigInt;

async sub app ($scope, $receive, $send) {
    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    my ($count, $total, $buffer) = (0, Math::BigInt->new(0), '');
    while (1) {
        my $event = await $receive->();
        die "Incomplete HTTP body\n" unless $event->{type} eq 'http.request';
        $buffer .= $event->{body} // '';

        # A chunk can end halfway through a number. Save the last piece
        # for the next read, even if it's empty. At EOF use every line.
        my @lines = split /\n/, $buffer, -1;
        $buffer = pop(@lines) // '' if $event->{more};

        for my $line (@lines) {
            next if $line =~ /^\s*$/a;
            my ($number) = $line =~ /^\s*(-?[0-9]+)\s*$/a
                or die "Expected an integer\n";
            ++$count;
            $total += $number;
            await $send->({
                type => 'http.response.body',
                body => "got $number, total $total\n",
                more => 1,
            });
        }
        last unless $event->{more};
    }

    my $unit = $count == 1 ? 'number' : 'numbers';
    await $send->({
        type => 'http.response.body',
        body => "done: $count $unit, total $total\n",
        more => 0,
    });
}

\&app;
