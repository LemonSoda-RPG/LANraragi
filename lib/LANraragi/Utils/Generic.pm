package LANraragi::Utils::Generic;

use strict;
use warnings;
use utf8;
use Cwd 'abs_path';
no warnings 'experimental';

use Digest::SHA qw(sha256_hex);
use Fcntl qw(O_WRONLY O_CREAT O_TRUNC);
use POSIX qw(:sys_wait_h);
use Socket qw(getaddrinfo getnameinfo NI_NUMERICHOST AF_INET AF_INET6 inet_pton);
use Time::HiRes qw(usleep);
use Mojo::Log;
use Mojo::URL;
use Mojo::Util qw(xml_escape);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json);
use Proc::Simple;
use MCE::Util;
use Config;
use Crypt::Passphrase;

use LANraragi::Utils::TempFolder qw(get_temp);
use LANraragi::Utils::String     qw(trim);
use LANraragi::Utils::Logging    qw(get_logger);

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );

BEGIN {
    if ( !IS_UNIX ) {
        require Win32::Process;
        Win32::Process->import(qw(NORMAL_PRIORITY_CLASS));
    }
}

# Generic Utility Functions.
use Exporter 'import';
our @EXPORT_OK = qw(is_image is_archive render_api_response get_tag_with_namespace shasum_str start_shinobu
  split_workload_by_cpu start_minion get_css_list generate_themes_header flat get_bytelength array_difference
  intersect_arrays filter_hash_by_keys exec_with_lock exec_with_lock_pure generate_css_detail get_version
  get_item_title get_authenticator validate_outbound_url write_pid_file read_pid_file is_pid_alive kill_pid_file);

# Version information
my $version_info;

# Checks if the provided file is an image.
# Uses non-capturing groups (?:) to avoid modifying the incoming argument.
sub is_image {
    return $_[0] =~ /^.+\.(?:png|jpg|gif|bmp|jpeg|jfif|webp|avif|heif|heic|jxl)$/i;
}

# Checks if the provided file is an archive.
sub is_archive {
    return $_[0] =~ /^.+\.(?:zip|rar|7z|tar|tar\.gz|lzma|xz|cbz|cbr|cb7|cbt|cbw|pdf|epub|tar\.zst|zst)$/i;
}

# Returns a human-readable title for the given ID (archive or tank).
sub get_item_title {
    my ($id) = @_;
    if ( $id =~ /^TANK/ ) {
        require LANraragi::Model::Tankoubon;
        my %tank = LANraragi::Model::Tankoubon::get_tankoubon($id);
        return $tank{name} // "";
    } else {
        require LANraragi::Model::Archive;
        return LANraragi::Model::Archive::get_title($id) // "";
    }
}

# Renders the basic success API JSON template, where the $mojo object inherits the openapi controller.
# Specifying an error message argument will set the success variable to 0.
sub render_api_response {
    my ( $mojo, $operation, $errormessage, $successMessage ) = @_;
    my $failed = ( defined $errormessage );

    $mojo->render(
        openapi => {
            operation      => $operation,
            error          => $failed ? xml_escape($errormessage) : "",
            success        => $failed ? 0                         : 1,
            successMessage => $failed ? ""                        : xml_escape($successMessage),
        },
        status => $failed ? 400 : 200
    );
}

# Find the first tag matching the given namespace, or return the default value.
sub get_tag_with_namespace {
    my ( $namespace, $tags, $default ) = @_;
    my @values = split( ',', $tags );

    foreach my $tag (@values) {
        my ( $namecheck, $value ) = split( ':', $tag );
        $namecheck = trim($namecheck);
        $value     = trim($value);

        if ( $namecheck eq $namespace ) {
            return $value;
        }
    }

    return $default;
}

# Split an array into an array of arrays, according to host CPU count.
sub split_workload_by_cpu {

    my ( $numCpus, @workload ) = @_;

    # Split the workload equally between all CPUs with an array of arrays
    my @sections;
    while (@workload) {
        foreach ( 0 .. $numCpus - 1 ) {
            if (@workload) {
                push @{ $sections[$_] }, shift @workload;
            }
        }
    }

    return @sections;
}

# Start a Minion worker if there aren't any available.
sub start_minion {
    my $mojo   = shift;
    my $logger = get_logger( "Minion", "minion" );

    if (IS_UNIX) {
        my $numcpus = MCE::Util::get_ncpu();
        $logger->info("Starting new Minion worker in subprocess with $numcpus parallel jobs.");

        my $worker = $mojo->app->minion->worker;
        $worker->status->{jobs} = $numcpus;
        $worker->on( dequeue => sub { pop->once( spawn => \&_spawn ) } );

        # https://github.com/mojolicious/minion/issues/76
        my $proc = Proc::Simple->new();
        $proc->start(
            sub {
                $logger->info("Minion worker $$ started");
                $worker->run;
                $logger->info("Minion worker $$ stopped");
                return 1;
            }
        );
        $proc->kill_on_destroy(0);

        # Store plain-text PID instead of serializing a Proc::Simple object
        write_pid_file( get_temp() . "/minion.pid",    $proc->pid );
        write_pid_file( get_temp() . "/minion.pid-s6", $proc->pid );
        return $proc;
    } else {
        my $proc;
        Win32::Process::Create( $proc, undef, "perl \"" . abs_path(".") . "/lib/Worker.pm\"", 0, NORMAL_PRIORITY_CLASS, "." );
        $logger->info( "Starting new Minion worker with PID " . $proc->GetProcessID() . "." );
        return $proc;
    }
}

sub _spawn {
    my ( $job, $pid )  = @_;
    my ( $id,  $task ) = ( $job->id, $job->task );
    my $logger = get_logger( "Minion Worker", "minion" );
    $job->app->log->debug(qq{Process $pid is performing job "$id" with task "$task"});
}

# Start Shinobu and return its Proc::Background object.
sub start_shinobu {
    my $mojo = shift;
    if (IS_UNIX) {
        my $proc = Proc::Simple->new();
        $proc->start( $^X, "./lib/Shinobu.pm" );
        $proc->kill_on_destroy(0);

        $mojo->LRR_LOGGER->debug( "Shinobu Worker new PID is " . $proc->pid );

        # Store plain-text PID instead of serializing a Proc::Simple object
        write_pid_file( get_temp() . "/shinobu.pid",    $proc->pid );
        write_pid_file( get_temp() . "/shinobu.pid-s6", $proc->pid );
        return $proc;
    } else {
        my $proc;
        Win32::Process::Create( $proc, undef, "perl \"" . abs_path(".") . "/lib/Shinobu.pm\"", 0, NORMAL_PRIORITY_CLASS, "." );
        open( my $fh, ">", get_temp() . "/shinobu.pid-s6" );
        print $fh $proc->GetProcessID();
        close($fh);
        $mojo->LRR_LOGGER->debug( "Shinobu Worker new PID is " . $proc->GetProcessID() );
        return $proc;
    }
}

#This function gives us a SHA hash for the passed data, which is used for thumbnail reverse search on E-H.
#First argument is the data, second is the algorithm to use. (1, 224, 256, 384, 512, 512224, or 512256)
#E-H only uses SHA-1 hashes.
sub shasum_str {

    my $digest = "";
    my $logger = get_logger( "Hash Computation", "lanraragi" );

    eval {
        my $ctx = Digest::SHA->new( $_[1] );
        $ctx->add( $_[0] );
        $digest = $ctx->hexdigest;
    };

    if ($@) {
        $logger->error( "Error building hash for " . $_[0] . " -- " . $@ );

        return "";
    }

    return $digest;
}

sub get_css_list {

    # Get all the available CSS sheets.
    my @css;
    opendir( my $dir, "./public/themes" ) or die $!;
    while ( my $file = readdir($dir) ) {
        if ( $file =~ /.+\.css/ ) { push( @css, $file ); }
    }
    closedir($dir);

    return @css;
}

# Craft list of css objects based on the available themes
sub generate_css_detail {

    my @css_list;

    foreach my $css_file (get_css_list) {

        my ( $css_name, $css_color ) = css_default_data($css_file);
        my $id = $css_file =~ s/\.css//gr;    # Strip extension for ID

        my $preview = "/img/theme_preview/$id.png";

        # Fallback for nonexisting previews
        unless ( -e "public$preview" ) {
            $preview = "/img/flubbed.gif";
        }

        my $css_info = {
            id      => $id,
            file    => $css_file,
            name    => $css_name,
            color   => $css_color,
            preview => $preview
        };

        push @css_list, $css_info;
    }

    return \@css_list;
}

# Print a dropdown list to select CSS, and adds <link> tags for all the style sheets present in the /style folder.
sub generate_themes_header {

    my $self    = shift;
    my $version = $self->LRR_VERSION;
    my @css     = get_css_list;

    # Html that we'll insert in the header to declare all the available styles.
    my $html = "";

    # Go through the css files
    for ( my $i = 0; $i < $#css + 1; $i++ ) {

        my $css_file = $css[$i];
        my ( $css_name, $css_color ) = css_default_data($css_file);
        my $css_url = $self->url_for("/themes/$css_file?$version");

        # If this is the default sheet, set it up as so.
        if ( $css[$i] eq LANraragi::Model::Config->get_style ) {

            $html .= qq(<link rel="stylesheet" type="text/css" title="$css_name" href="$css_url">);

            # Add the main color as a theme-color meta tag
            $html .= qq(<meta name="theme-color" content="$css_color">);
        } else {
            $html .= qq(<link rel="alternate stylesheet" type="text/css" title="$css_name" href="$css_url">);
        }
    }

    return $html;
}

# Assign a name and an accent color to the css file passed. You can add names by adding cases.
# Note: CSS files added to the /themes folder will ALWAYS be pickable by the users no matter what.
# All this sub does is give .css files prettier names in the dropdown. Files without a name here will simply show as their filename to the users.
sub css_default_data {
    if    ( $_[0] eq "g.css" )            { return ( "H-Verse",   "#5F0D1F" ) }
    elsif ( $_[0] eq "modern.css" )       { return ( "Hachikuji", "#34353B" ) }
    elsif ( $_[0] eq "modern_clear.css" ) { return ( "Yotsugi",   "#34495E" ) }
    elsif ( $_[0] eq "modern_red.css" )   { return ( "Nadeko",    "#D83B66" ) }
    elsif ( $_[0] eq "ex.css" )           { return ( "Sad Panda", "#43464E" ) }
    else                                  { return ( $_[0],       "#34353B" ) }
}

sub flat {
    return map { ref eq 'ARRAY' ? @$_ : $_ } @_;
}

# Get the byte length of a string.
sub get_bytelength {
    use bytes;
    return length shift;
}

# Gets right difference between 2 arrays.
sub array_difference {
    my ( $array1, $array2 ) = @_;

    my %seen;
    my @difference;

    # Add all elements from array1 to the hash
    $seen{$_} = 1 for @$array1;

    # Check elements in array2 and add the ones not seen in array1 to the difference array
    foreach my $element (@$array2) {
        push @difference, $element unless $seen{$element};
    }

    return @difference;
}

# intersect_arrays(@array1, @array2, $isneg)
# Intersect two arrays and return the result. If $isneg is true, return the difference instead.
sub intersect_arrays {

    my ( $array1, $array2, $isneg ) = @_;

    # If array1 is empty, just return an empty array or the second array if $isneg is true
    if ( scalar @$array1 == 0 ) {
        return $isneg ? @$array2 : ();
    }

    # If array2 is empty, die since this sub shouldn't even be used in that case
    if ( scalar @$array2 == 0 ) {
        die "intersect_arrays called with an empty array2";
    }

    my %hash = map { $_ => 1 } @$array1;
    my @result;

    if ($isneg) {
        @result = grep { !exists $hash{$_} } @$array2;
    } else {
        @result = grep { exists $hash{$_} } @$array2;
    }

    return @result;
}

sub filter_hash_by_keys {

    my ( $allowed_keys, %hash ) = @_;

    # Convert the array of allowed keys into a hash for quick lookup
    my %allowed_keys_hash = map { $_ => 1 } @$allowed_keys;

    # Iterate over the keys in the hash and delete those not in the allowed keys
    foreach my $key ( keys %hash ) {
        delete $hash{$key} unless exists $allowed_keys_hash{$key};
    }

    return %hash;
}

# TODO: Probably rename to exec_with_lock_render
# Execute a function under a redis lock context.
# If the lock cannot be acquired, renders a 423 error and returns false,
# otherwise executes the function and returns true (or rethrows error if any).
# Automatically cleans up the lock and connection after execution.
sub exec_with_lock {

    my ( $mojo, $lock_name, $operation, $resource_id, $func, $ttl ) = @_;

    my ( $acquired, $response ) = exec_with_lock_pure( [$lock_name], $func, undef, $ttl );

    if ( !$acquired ) {
        $mojo->render(
            json => {
                operation => $operation,
                success   => 0,
                error     => "Locked resource: $resource_id."
            },
            status => 423
        );
        return 0;
    }

    return 1;

}

# TODO: Probably rename to exec_with_lock
# exec_with_lock_pure( \@lock_names, $func, $redis (optional), $ttl (optional), $max_retries (optional) )
# Execute a function under a multi-lock context.
# Does not implement lock_name sorting,
# so locks should be passed in a deterministic order to avoid deadlocking.
# For high-level, fast operations, as the expiry defaults to 10s.
# Returns a tuple ($acquired, $response), where $response is
# function response (if any) if acquired, or undef if not acquired.
# Redis connection is optional; if not supplied, a managed connection will be created.
sub exec_with_lock_pure {

    my $lock_names  = shift;
    my $func        = shift;
    my $redis       = shift;
    my $ttl         = shift // 10;
    my $max_retries = shift // 3;
    my $own_redis   = 0;

    die "Lock name list cannot be empty" unless scalar(@$lock_names);

    # prepare the script for token release
    # tokens demonstrate ownership over a redis lock, and is used to prevent workers
    # from deleting locks that don't belong to them.
    # https://redis.io/docs/latest/develop/clients/patterns/distributed-locks/#correct-implementation-with-a-single-instance
    my $release_lua = <<'LUA';
    if redis.call('GET', KEYS[1]) == ARGV[1] then
        return redis.call('DEL', KEYS[1])
    end
    return 0
LUA

    # create managed redis connection if not passed
    unless ( defined $redis ) {
        $redis     = LANraragi::Model::Config->get_redis_config;
        $own_redis = 1;
    }

    # try to acquire all locks, with brief jittered retries on contention
    my @lock_name_stack = ();
    my $redis_failed    = 0;
    for my $attempt ( 0 .. $max_retries ) {
        @lock_name_stack = ();
        $redis_failed    = 0;

        foreach my $lock_name (@$lock_names) {
            my $token = sha256_hex( $lock_name . ":" . $$ . ":" . time() . ":" . rand() );
            my $lock  = eval { $redis->set( $lock_name, $token, 'NX', 'EX', $ttl ) };
            if ( my $acquire_error = $@ ) {

                # If a lock acquisition failure happens, then a problem has occurred with Redis.
                get_logger( "Concurrency", "lanraragi" )->error("Failed to acquire lock $lock_name: $acquire_error");
                $redis_failed = 1;
                last;
            }
            last unless $lock;
            push( @lock_name_stack, [ $lock_name, $token ] );
        }

        last if scalar(@lock_name_stack) == scalar(@$lock_names);

        # Release any partially acquired locks before retrying or giving up
        while (@lock_name_stack) {
            my ( $lock_name, $token ) = @{ pop(@lock_name_stack) };
            my $release_error = eval { $redis->eval( $release_lua, 1, $lock_name, $token ); 1 } ? undef : $@;
            get_logger( "Concurrency", "lanraragi" )->error("Failed to release lock ($lock_name): $release_error")
              if $release_error;
        }

        last if $redis_failed || $attempt == $max_retries;
        usleep( int( ( 30 + rand(50) ) * 1000 ) );
    }

    # if a single lock fails to acquire after retries, close managed connection and return failure
    unless ( scalar(@lock_name_stack) == scalar(@$lock_names) ) {
        if ($own_redis) {
            my $close_error = eval { $redis->quit(); 1 } ? undef : $@;
            get_logger( "Concurrency", "lanraragi" )->error("Failed to close Redis connection: $close_error") if $close_error;
        }
        return 0, undef;
    }

    # run the actual business logic (and collect response)
    my $response = eval { $func->(); };
    my $fn_err   = $@;

    # release all previously acquired locks in reverse order.
    while (@lock_name_stack) {
        my ( $lock_name, $token ) = @{ pop(@lock_name_stack) };
        my $release_error = eval { $redis->eval( $release_lua, 1, $lock_name, $token ); 1 } ? undef : $@;
        get_logger( "Concurrency", "lanraragi" )->error("Failed to release lock after evaluation ($lock_name): $release_error")
          if $release_error;
    }

    # close managed connection
    my $close_error = eval { $redis->quit() if $own_redis; 1 } ? undef : $@;
    get_logger( "Concurrency", "lanraragi" )->error("Failed to close Redis connection after evaluation: $close_error")
      if $close_error;

    # throw error if exists
    die $fn_err if $fn_err;
    return 1, $response;

}

sub get_version {
    # Load package.json to get version/vername/description
    $version_info = decode_json( Mojo::File->new('package.json')->slurp ), shift unless $version_info;
    return $version_info;
}

sub get_authenticator {
    my $authenticator = Crypt::Passphrase->new(
        encoder => {
            module  => "Bcrypt",
            subtype => "2a",

            # Bcrypt's default cost here is 14, which takes ~0.6s to verify on a
            # desktop and over a second on slower hardware. Password
            # verification is on the hot path (login, plus the password-check on
            # every index page load), so use 12: still within current
            # recommendations, but roughly 4x faster. Existing hashes are
            # rehashed to this cost on the next successful login.
            cost => 12
        },
    );
    return $authenticator;
}

# Write a plain-text integer PID file (0600 on Unix) instead of Storable serialization.
sub write_pid_file {
    my ( $file, $pid ) = @_;
    return unless defined $file && defined $pid && $pid =~ /\A(\d+)\z/;

    if (IS_UNIX) {
        sysopen( my $fh, $file, O_WRONLY | O_CREAT | O_TRUNC, 0600 ) or return;
        print $fh $1;
        close($fh);
    } else {
        open( my $fh, ">", $file ) or return;
        print $fh $1;
        close($fh);
    }
    return 1;
}

# Read a plain-text integer PID file. Returns positive integer PID or undef.
sub read_pid_file {
    my ($file) = @_;
    return undef unless defined $file && -f $file;

    open( my $fh, "<", $file ) or return undef;
    my $raw = <$fh>;
    close($fh);

    return undef unless defined $raw;
    $raw =~ s/\s+//g;
    return ( $raw =~ /\A([1-9]\d*)\z/ ) ? int($1) : undef;
}

# Check whether a Unix PID is alive (reaping zombie child if applicable).
sub is_pid_alive {
    my ($pid) = @_;
    return 0 unless defined $pid && $pid =~ /\A[1-9]\d*\z/;
    waitpid( $pid, WNOHANG ) if IS_UNIX;
    return kill( 0, $pid ) ? 1 : 0;
}

# Terminate the process stored in a plain-text PID file and remove the file.
sub kill_pid_file {
    my ($file) = @_;
    my $pid = read_pid_file($file);
    if ( defined $pid ) {
        kill( 'TERM', $pid );
        unlink($file);
        return $pid;
    }
    unlink($file) if defined $file && -e $file;
    return undef;
}

sub _is_forbidden_ipv4 {
    my ( $v4_bytes, $allow_private ) = @_;
    my ( $a, $b, $c, $d ) = unpack( 'C4', $v4_bytes );

    # Always block unspecified, loopback, and link-local/cloud metadata ranges
    return 1 if $a == 0 || $a == 127 || ( $a == 169 && $b == 254 );

    unless ($allow_private) {
        return 1 if $a == 10;
        return 1 if $a == 172 && $b >= 16 && $b <= 31;
        return 1 if $a == 192 && $b == 168;
        return 1 if $a == 100 && $b >= 64 && $b <= 127;    # CGNAT
        return 1 if $a >= 224;                             # Multicast/reserved
    }
    return 0;
}

sub _is_forbidden_ip {
    my ( $ip, $allow_private ) = @_;
    return 1 unless defined $ip && length($ip);

    # Strip IPv6 zone identifier if present
    $ip =~ s/%.*$//;

    if ( my $v4 = inet_pton( AF_INET, $ip ) ) {
        return _is_forbidden_ipv4( $v4, $allow_private );
    }

    if ( my $v6 = inet_pton( AF_INET6, $ip ) ) {

        # IPv4-mapped IPv6 address (::ffff:a.b.c.d)
        if ( substr( $v6, 0, 12 ) eq ( "\x00" x 10 . "\xff\xff" ) ) {
            return _is_forbidden_ipv4( substr( $v6, 12, 4 ), $allow_private );
        }

        # Unspecified (::) and loopback (::1)
        return 1 if $v6 eq ( "\x00" x 16 ) || $v6 eq ( "\x00" x 15 . "\x01" );

        my $b0 = ord( substr( $v6, 0, 1 ) );
        my $b1 = ord( substr( $v6, 1, 1 ) );

        # Link-local fe80::/10
        return 1 if $b0 == 0xfe && ( $b1 & 0xc0 ) == 0x80;

        unless ($allow_private) {
            return 1 if ( $b0 & 0xfe ) == 0xfc;    # Unique local fc00::/7
            return 1 if $b0 == 0xff;               # Multicast ff00::/8
        }
        return 0;
    }

    return 1;
}

# Validate an outbound HTTP(S) URL against SSRF (scheme + resolved IP checks).
# Dies with a descriptive error if invalid or blocked.
# Set LRR_ALLOW_PRIVATE_URLS=1 to permit RFC1918/ULA LAN hosts (loopback/metadata stay blocked).
sub validate_outbound_url {
    my ($url_str) = @_;
    die "Invalid URL.\n" unless defined $url_str && length($url_str);

    my $u      = Mojo::URL->new($url_str);
    my $scheme = lc( $u->scheme // '' );
    die "Unsupported URL scheme '$scheme' (only http and https are allowed).\n"
      unless $scheme eq 'http' || $scheme eq 'https';

    my $host = $u->host;
    die "URL is missing a host.\n" unless defined $host && length($host);

    # Strip brackets around literal IPv6 hosts
    $host =~ s/^\[(.*)\]$/$1/;

    my $allow_private = $ENV{LRR_ALLOW_PRIVATE_URLS} ? 1 : 0;

    my ( $err, @res ) = getaddrinfo( $host, undef, {} );
    die "Could not resolve host '$host': $err\n" if $err || !@res;

    for my $ai (@res) {
        my ( $nerr, $ip ) = getnameinfo( $ai->{addr}, NI_NUMERICHOST );
        die "Could not inspect resolved address for host '$host'.\n" if $nerr || !defined $ip;
        if ( _is_forbidden_ip( $ip, $allow_private ) ) {
            die "Blocked outbound request to restricted address ($host -> $ip).\n";
        }
    }

    return $u->to_string;
}

1;
