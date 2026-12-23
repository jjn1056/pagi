package JobRunner::HTTP;

use v5.40;

use Future::AsyncAwait;
use JSON::MaybeXS;

use JobRunner::Queue qw(
    create_job get_job get_all_jobs cancel_job
    get_queue_stats clear_completed_jobs
);
use JobRunner::Jobs qw(get_job_types validate_job_params);
use JobRunner::Worker qw(get_worker_stats);

my $JSON = JSON::MaybeXS->new->utf8->canonical->allow_nonref;

sub handler ($dir) {
    # Three small assets, loaded once before the server accepts requests.
    my %types = (
        '/index.html'    => 'text/html; charset=utf-8',
        '/js/app.js'     => 'application/javascript; charset=utf-8',
        '/css/style.css' => 'text/css; charset=utf-8',
    );
    my %assets;
    for my $path (keys %types) {
        open my $fh, '<:raw', "$dir$path" or die "$dir$path: $!";
        local $/;
        $assets{$path} = <$fh>;
    }

    return async sub ($scope, $receive, $send) {
        my ($method, $path) = @$scope{qw(method path)};
        $path = '/index.html' if $path eq '/';
        my ($status, $type, $body);
        if ($method eq 'GET' && exists $assets{$path}) {
            ($status, $type, $body) = (200, $types{$path}, $assets{$path});
        } else {
            my ($code, $data) = await _api($method, $path, $receive);
            ($status, $type, $body) = ($code, 'application/json', $JSON->encode($data));
        }

        await $send->({
            type => 'http.response.start', status => $status,
            headers => [['content-type', $type]],
        });
        await $send->({ type => 'http.response.body', body => $body, more => 0 });
    };
}

async sub _api ($method, $path, $receive) {
    if ($method eq 'GET') {
        return (200, { queue => get_queue_stats(), worker => get_worker_stats() })
            if $path eq '/api/stats';
        return (200, get_job_types()) if $path eq '/api/job-types';
        return (200, get_all_jobs()) if $path eq '/api/jobs';
    }
    if ($method eq 'POST') {
        return await _create_job($receive) if $path eq '/api/jobs';
        return (200, { cleared => clear_completed_jobs() }) if $path eq '/api/jobs/clear-completed';
    }
    if (my ($id) = $path =~ m{\A/api/jobs/([0-9]+)\z}) {
        my $job = get_job($id) or return (404, { error => "Job not found: $id" });
        return (200, $job) if $method eq 'GET';
        if ($method eq 'DELETE') {
            return (200, { success => JSON::MaybeXS::true, job_id => $id }) if cancel_job($id);
            return (400, { error => "Cannot cancel job in status: $job->{status}", job_id => $id });
        }
    }
    return (404, { error => "Not found: $path" });
}

async sub _create_job ($receive) {
    my $body = '';
    while (1) {
        my $event = await $receive->();
        die "Incomplete HTTP body\n" unless $event->{type} eq 'http.request';
        $body .= $event->{body} // '';
        last unless $event->{more};
    }

    my $data;
    try { $data = $JSON->decode($body) }
    catch ($error) { return (400, { error => 'Invalid JSON body' }) }
    return (400, { error => 'Invalid JSON body' }) unless ref $data eq 'HASH';

    my $kind = $data->{job_type};
    my ($valid, $error, $params) = validate_job_params($kind, $data->{params});
    return (400, { error => $error }) unless $valid;
    my $job = get_job(create_job($kind, $params));
    return (201, { $job->%{qw(id type params status created_at)} });
}

1;

__END__

# NAME

JobRunner::HTTP - REST API and static file handler

# DESCRIPTION

Handles HTTP requests for the Job Runner application.

## API Endpoints

- **GET /api/stats** - Queue and worker statistics
- **GET /api/job-types** - Available job types
- **GET /api/jobs** - List all jobs
- **POST /api/jobs** - Create a new job
- **GET /api/jobs/:id** - Get job details
- **DELETE /api/jobs/:id** - Cancel a job
- **POST /api/jobs/clear-completed** - Clear finished jobs
