package LANraragi::Controller::Api::Minion;
use Mojo::Base 'Mojolicious::Controller';

use Mojo::JSON qw(encode_json decode_json);
use Redis;

use LANraragi::Model::Stats;
use LANraragi::Utils::Generic    qw(render_api_response);
use LANraragi::Utils::Plugins    qw(get_plugin get_plugins use_plugin);

# Returns basic info for the given Minion job id.
sub minion_job_status {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('jobid');
    my $job  = $self->minion->job($id);

    if ($job) {

        my %info = %{ $job->info };
        my $err = defined $info{error} ? $info{error} : "";

        # Render a basic json containing the minion job info
        $self->render(
            openapi => {
                task  => $info{task},
                state => $info{state},
                notes => $info{notes},
                error => $err
            }
        );

    } else {
        render_api_response( $self, "minion_job_status", "No job with this ID." );
    }
}

# Returns the full info for the given Minion job id.
sub minion_job_detail {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('jobid');
    my $job  = $self->minion->job($id);

    if ($job) {
        $self->render( openapi => $job->info );
    } else {
        render_api_response( $self, "minion_job_detail", "No job with this ID." );
    }
}

my %ALLOWED_MINION_TASKS = map { $_ => 1 } qw(
    thumbnail_task
    tank_thumbnail_task
    page_thumbnails
    regen_all_thumbnails
    find_duplicates
    build_stat_hashes
    download_url
    run_plugin
    backup_json
);

my %THUMBDIR_ARG0_TASKS = map { $_ => 1 } qw(
    thumbnail_task
    tank_thumbnail_task
    regen_all_thumbnails
);

# Queues a job into Minion.
sub queue_minion_job {

    my ($self)   = shift->openapi->valid_input or return;
    my $jobname  = $self->stash('jobname');
    my $raw_args = $self->req->param('args');
    my $priority = $self->req->param('priority') // 0;

    unless ( defined $jobname && $ALLOWED_MINION_TASKS{$jobname} ) {
        return render_api_response( $self, "queue_minion_job", "Job type '$jobname' is not allowed via this API." );
    }

    unless ( $priority =~ /\A-?\d+\z/ ) {
        return render_api_response( $self, "queue_minion_job", "Invalid priority value." );
    }

    my $decoded_args = eval { decode_json( $raw_args // '' ) };
    if ( $@ || ref($decoded_args) ne 'ARRAY' ) {
        return render_api_response( $self, "queue_minion_job", "Invalid args parameter: must be a JSON array." );
    }

    # Prevent callers from injecting arbitrary filesystem paths into thumbnail tasks
    if ( $THUMBDIR_ARG0_TASKS{$jobname} ) {
        $decoded_args->[0] = $self->LRR_CONF->get_thumbdir;
    }

    my $jobid = $self->minion->enqueue( $jobname => $decoded_args => { priority => int($priority) } );

    $self->render(
        openapi => {
            operation => "queue_minion_job",
            success   => 1,
            job       => $jobid
        }
    );
}

1;

