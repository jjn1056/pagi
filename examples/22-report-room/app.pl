use v5.40;
use File::Basename qw(dirname);
use File::Spec;
use Future 0.51;
use Future::AsyncAwait;
use Future::IO;
use JSON::PP qw(encode_json);

my $dir = dirname(File::Spec->rel2abs(__FILE__));
require "$dir/Batch.pm";
my $page = do {
    open my $fh, '<:raw', "$dir/index.html" or die "index.html: $!";
    local $/;
    <$fh>;
};
my ($current, $serial);

# The worker owns the batch. It keeps the result for late arrivals.
sub start_batch ($mode) {
    my $job = Batch::start(++$serial, $mode);
    # Wake viewers on either outcome. The batch keeps the rows or failure.
    $job->{finished} = Future->wait_all($job->{work});
    return $job;
}

sub watch ($job, $conn, $short) {
    return Future->done if $job->{work}->is_ready;
    my @deadline = $short ? (Future::IO->sleep(2)) : ();
    my $wait = Future->wait_any(
        also => $job->{finished},
        $conn->end_future,
        @deadline,
    );
    ++$job->{state}{waiting};
    $wait->on_ready(sub { --$job->{state}{waiting} });
    return $wait;
}

async sub stream ($scope, $send) {
    my $conn = $scope->{'pagi.connection'};
    my ($id, $short) = $scope->{path} =~ m{\A/watch/([0-9]+)(/short)?\z};
    my $job = $current;

    await $send->({ type => 'sse.start', status => 200 });
    my ($event, $data) = ('stale', 'This batch is no longer available.');
    if ($job && defined $id && $id == $job->{state}{id}) {
        await $send->({ type => 'sse.send', event => 'joined', data => "$id" });
        return unless $conn->is_connected;
        await watch($job, $conn, $short);
        return unless $conn->is_connected;

        if (!$job->{work}->is_ready) {
            ($event, $data) = ('withdrawn', 'Stopped waiting after 2 seconds.');
        } elsif ($job->{work}->is_failed) {
            ($event, $data) = ('failed', $job->{state}{status});
        } else {
            ($event, $data) = ('result', encode_json([$job->{work}->get]));
        }
    }
    await $send->({ type => 'sse.send', event => $event, data => $data });
    await $send->({ type => 'sse.close' }) if $conn->is_connected;
}

async sub lifespan ($receive, $send) {
    await $receive->();  # lifespan.startup
    await $send->({ type => 'lifespan.startup.complete' });

    await $receive->();  # lifespan.shutdown
    # Batch already logs failures. Wait for the child to be reaped.
    await $current->{finished} if $current;
    return await $send->({ type => 'lifespan.shutdown.complete' });
}

async sub ($scope, $receive, $send) {
    return await lifespan($receive, $send) if $scope->{type} eq 'lifespan';
    my $conn = $scope->{'pagi.connection'};
    return unless $conn->is_connected;
    return await stream($scope, $send) if $scope->{type} eq 'sse';
    die "HTTP or SSE only\n" unless $scope->{type} eq 'http';

    my ($method, $path) = @$scope{qw(method path)};
    my ($status, $type, $body) = (404, 'text/plain', 'Not found');
    if ($method eq 'GET' && $path eq '/') {
        ($status, $type, $body) = (200, 'text/html; charset=utf-8', $page);
    } elsif ($method eq 'GET' && $path eq '/state') {
        my $state = $current ? $current->{state} : { status => 'idle' };
        ($status, $type, $body) = (200, 'application/json', encode_json($state));
    } elsif ($method eq 'POST' && $path =~ m{\A/run/(sales|empty|fail)\z}) {
        my $busy = $current && !$current->{work}->is_ready;
        $current = start_batch($1) unless $busy;
        ($status, $type, $body) = ($busy ? 409 : 202, 'application/json', encode_json($current->{state}));
    }
    await $send->({ type => 'http.response.start', status => $status,
        headers => [['content-type', $type], ['cache-control', 'no-store']] });
    await $send->({ type => 'http.response.body', body => $body, more => 0 });
};
