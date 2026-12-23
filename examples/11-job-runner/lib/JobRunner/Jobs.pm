package JobRunner::Jobs;

use v5.40;

use Exporter 'import';
use Future;
use Future::AsyncAwait;
use Future::IO;

our @EXPORT_OK = qw(
    get_job_types
    validate_job_params execute_job
);

my %JOB_TYPES = (
    countdown => {
        description => 'Count down from N seconds',
        params => [
            { name => 'seconds', type => 'integer', default => 10, min => 1, max => 60,
              description => 'Number of seconds to count down' },
        ],
        execute => \&_execute_countdown,
    },
    prime => {
        description => 'Find prime numbers up to N',
        params => [
            { name => 'limit', type => 'integer', default => 1000, min => 10, max => 100000,
              description => 'Find primes up to this number' },
        ],
        execute => \&_execute_prime,
    },
    fibonacci => {
        description => 'Calculate Fibonacci sequence',
        params => [
            { name => 'count', type => 'integer', default => 20, min => 5, max => 50,
              description => 'Number of Fibonacci numbers to calculate' },
        ],
        execute => \&_execute_fibonacci,
    },
    echo => {
        description => 'Echo a message after delay',
        params => [
            { name => 'message', type => 'string', default => 'Hello, World!', max_length => 200,
              description => 'Message to echo back' },
            { name => 'delay', type => 'integer', default => 3, min => 1, max => 30,
              description => 'Delay in seconds before echoing' },
        ],
        execute => \&_execute_echo,
    },
);

sub get_job_types {
    my @types;
    for my $name (keys %JOB_TYPES) {
        my $type = $JOB_TYPES{$name};
        push @types, { name => $name, description => $type->{description}, params => $type->{params} };
    }
    return \@types;
}

sub validate_job_params ($type_name, $params //= {}) {
    return (0, "Missing 'job_type' field") unless $type_name;
    return (0, 'Expected a params object') unless ref $params eq 'HASH';
    my $type = $JOB_TYPES{$type_name} or return (0, "Unknown job type: $type_name");

    for my $field ($type->{params}->@*) {
        my $name = $field->{name};
        my $value = $params->{$name} // $field->{default};
        my $label = "Parameter '$name'";
        if ($field->{type} eq 'integer') {
            return (0, "$label must be an integer") unless $value =~ /^\d+$/;
            $value = int($value);
            return (0, "$label must be at least $field->{min}") if $value < $field->{min};
            return (0, "$label must be at most $field->{max}") if $value > $field->{max};
        } else {
            return (0, "$label cannot be empty") unless length $value;
            return (0, "$label is too long (max $field->{max_length})")
                if length($value) > $field->{max_length};
        }
        $params->{$name} = $value;
    }
    return (1, undef, $params);
}

#
# Job Execution
#

sub execute_job ($job, $progress_cb, $cancel_check) {
    my $job_type = $JOB_TYPES{$job->{type}};

    unless ($job_type) {
        return Future->fail("Unknown job type: $job->{type}");
    }

    return $job_type->{execute}->($job, $progress_cb, $cancel_check);
}

#
# Job Type Implementations
#

async sub _execute_countdown ($job, $progress_cb, $cancel_check) {
    my $seconds = $job->{params}{seconds} // 10;
    my $remaining = $seconds;

    while ($remaining > 0) {
        # Check for cancellation
        die "Job cancelled" if $cancel_check->();

        # Calculate progress
        my $elapsed = $seconds - $remaining;
        my $percent = int(($elapsed / $seconds) * 100);
        my $message = "$remaining second" . ($remaining == 1 ? '' : 's') . " remaining...";

        $progress_cb->($percent, $message);

        # Wait 1 second
        await Future::IO->sleep(1);

        $remaining--;
    }

    # Final progress update
    $progress_cb->(100, 'Complete!');

    return {
        message  => "Countdown complete!",
        duration => $seconds,
    };
}

async sub _execute_prime ($job, $progress_cb, $cancel_check) {
    my $limit = $job->{params}{limit} // 1000;
    my @primes;
    my $checked = 0;
    my $last_update = 0;

    for my $n (2 .. $limit) {
        # Check for cancellation periodically
        die "Job cancelled" if $cancel_check->();

        # Check if prime
        my $is_prime = 1;
        for my $d (2 .. int(sqrt($n))) {
            if ($n % $d == 0) {
                $is_prime = 0;
                last;
            }
        }
        push @primes, $n if $is_prime;

        $checked++;

        # Update progress every 5%
        my $percent = int(($checked / ($limit - 1)) * 100);
        if ($percent >= $last_update + 5) {
            $progress_cb->($percent, "Checked $checked numbers, found " . scalar(@primes) . " primes...");
            $last_update = $percent;

            # Yield to event loop periodically
            await Future::IO->sleep(0.01) if $percent % 20 == 0;
        }
    }

    $progress_cb->(100, 'Complete!');

    return {
        message     => "Found " . scalar(@primes) . " prime numbers up to $limit",
        prime_count => scalar(@primes),
        largest     => $primes[-1],
        sample      => [ @primes[0..9] ],  # First 10 primes
    };
}

async sub _execute_fibonacci ($job, $progress_cb, $cancel_check) {
    my $count = $job->{params}{count} // 20;
    my @fib = (0, 1);

    for my $i (2 .. $count - 1) {
        die "Job cancelled" if $cancel_check->();

        push @fib, $fib[-1] + $fib[-2];

        my $percent = int(($i / ($count - 1)) * 100);
        $progress_cb->($percent, "Calculated F($i) = $fib[-1]");

        # Small delay to make progress visible
        await Future::IO->sleep(0.1);
    }

    $progress_cb->(100, 'Complete!');

    return {
        message  => "Calculated $count Fibonacci numbers",
        count    => $count,
        sequence => \@fib,
        last     => $fib[-1],
    };
}

async sub _execute_echo ($job, $progress_cb, $cancel_check) {
    my $message = $job->{params}{message} // 'Hello, World!';
    my $delay = $job->{params}{delay} // 3;

    for my $i (1 .. $delay) {
        die "Job cancelled" if $cancel_check->();

        my $remaining = $delay - $i + 1;
        my $percent = int((($i - 1) / $delay) * 100);
        $progress_cb->($percent, "Echoing in $remaining second" . ($remaining == 1 ? '' : 's') . "...");

        await Future::IO->sleep(1);
    }

    $progress_cb->(100, 'Complete!');

    return {
        message => $message,
        echoed  => $message,
        delay   => $delay,
    };
}

1;

__END__

# NAME

JobRunner::Jobs - Job type definitions and execution

# DESCRIPTION

Defines available job types, their parameters, and execution logic.

## Job Types

- **countdown** - Count down from N seconds with progress updates
- **prime** - Find all prime numbers up to N
- **fibonacci** - Calculate Fibonacci sequence up to N terms
- **echo** - Echo a message back after a delay
