use v5.24;
use warnings;
use File::Basename qw(dirname);
use File::Spec;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Future::IO::Impl::IOAsync;  # waitpid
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
sub start_batch {
    my ($mode) = @_;
    my $job = Batch::start(++$serial, $mode);
    my $waiting = $job->{waiting} = {};
    $job->{work}->on_ready(sub {
        for my $id (keys %$waiting) {
            # A reader can resume immediately and retire another reader.
            my $viewer = delete $waiting->{$id} or next;
            $viewer->done(1);
        }
    });
    return $job;
}

# One disposable Future per viewer. A true result means the job settled,
# including a failure or a successful report with no matching sales.
async sub watch {
    my ($job, $conn, $short) = @_;
    return 1 if $job->{work}->is_ready;

    my $id = ++$job->{serial};
    my $view = $job->{waiting}{$id} = Future->new;
    ++$job->{state}{waiting};
    my $leave = sub {
        my $pending = delete $job->{waiting}{$id} or return;
        $pending->done(0);
    };
    my $registration = $conn->on_end($leave);
    my $timer = $short ? Future::IO->sleep(2)->on_ready($leave) : undef;
    my $finished = await $view;
    --$job->{state}{waiting};
    $registration->remove;
    $timer->cancel if $timer && !$timer->is_ready;
    die scalar $timer->failure if $timer && $timer->is_failed;
    return $finished;
}

async sub stream {
    my ($scope, $send) = @_;
    my $conn = $scope->{'pagi.connection'};
    my ($id, $short) = $scope->{path} =~ m{\A/watch/([0-9]+)(/short)?\z};
    my $job = $current;

    await $send->({ type => 'sse.start', status => 200 });
    return unless $conn->is_connected;
    my ($event, $data) = ('stale', 'This batch is no longer available.');
    if ($job && defined $id && $id == $job->{state}{id}) {
        await $send->({ type => 'sse.send', event => 'joined', data => "$id" });
        return unless $conn->is_connected;
        my $finished = await watch($job, $conn, $short);
        return unless $conn->is_connected;

        if (!$finished) {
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

async sub lifespan {
    my ($receive, $send) = @_;
    while (1) {
        my $event = await $receive->();
        if ($event->{type} eq 'lifespan.startup') {
            await $send->({ type => 'lifespan.startup.complete' });
        } elsif ($event->{type} eq 'lifespan.shutdown') {
            # Batch already logs failures. Wait for the child to be reaped.
            await Future->wait_all($current->{work}) if $current;
            return await $send->({ type => 'lifespan.shutdown.complete' });
        }
    }
}

async sub {
    my ($scope, $receive, $send) = @_;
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
    await $send->({ type => 'http.response.body', body => $body, more => 0 })
        if $conn->is_connected;
};
