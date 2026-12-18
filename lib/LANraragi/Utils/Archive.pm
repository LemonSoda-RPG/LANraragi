package LANraragi::Utils::Archive;

use v5.36;
use experimental 'try';
use feature 'state';

use strict;
use warnings;
use utf8;

use Time::HiRes qw(gettimeofday);
use File::Basename;
use File::Path qw(remove_tree make_path);
use File::Find qw(finddepth);
use File::Copy qw(move);
use File::Temp qw(tempfile);
use Encode;
use Encode::Guess qw/euc-jp shiftjis 7bit-jis/;
use Redis;
use Cwd qw(abs_path);
use Data::Dumper;
use Archive::Libarchive qw( ARCHIVE_OK );
use Archive::Libarchive::Extract;
use Archive::Libarchive::Peek;
use File::Temp qw(tempdir);
use POSIX      qw(strerror);
use Mojo::DOM;
use Mojo::URL;
use Mojo::UserAgent;

use LANraragi::Utils::TempFolder qw(get_temp);
use LANraragi::Utils::Logging    qw(get_logger);
use LANraragi::Utils::Generic    qw(is_image shasum_str validate_outbound_url);
use LANraragi::Utils::Redis      qw(redis_decode redis_encode);
use LANraragi::Utils::Path       qw(get_archive_path open_path_or_die);
use LANraragi::Utils::Resizer    qw(get_resizer);
use LANraragi::Utils::PageCache  qw(fetch put);

# Utilitary functions for handling Archives.
# Relies on Libarchive (for zip, cbz), VIPS (for PDFs) and Mojo::UserAgent (for CBW web comics).
use Exporter 'import';
our @EXPORT_OK =
  qw(is_file_in_archive extract_file_from_archive extract_single_file extract_thumbnail generate_thumbnail get_filelist is_cbw parse_cbw_urls cbw_prefetch);

use constant {
    MAX_CBW_RANGE      => 5000,
    MAX_CBW_PAGES      => 10000,
    MAX_CBW_URL_CACHE  => 200,
    MAX_CBW_IMAGE_SIZE => 50 * 1024 * 1024,
    MAX_CBW_REDIRECTS  => 5,
};

sub is_pdf {
    my ( $filename, $dirs, $suffix ) = fileparse( $_[0], qr/\.[^.]*/ );
    return ( $suffix eq ".pdf" );
}

# CBW (ComicBookWeb) files are XML metadata files that reference remote page images by URL.
# They contain no image data themselves; LRR proxies and caches those images on demand.
# See https://wiki.mobileread.com/wiki/CBW
sub is_cbw {
    my ( $filename, $dirs, $suffix ) = fileparse( $_[0], qr/\.[^.]*/ );
    return ( lc($suffix) eq ".cbw" );
}

# parse_cbw_xml($xml)
# Pure function: parses CBW XML content and returns an ordered list of page image URLs.
# Handles <Variables> ({Key} substitution) and the [format:a-b] range syntax in Image URLs.
# Dies with a descriptive message if the XML is malformed or contains no images.
sub parse_cbw_xml ($xml) {

    die "CBW file is empty.\n" unless defined($xml) && length($xml);

    # xml(1) keeps attribute case intact (Url, Key, Value...) and enforces XML semantics.
    my $dom = Mojo::DOM->new->xml(1)->parse($xml);

    my $root = $dom->at('WebComic');
    die "Not a valid CBW file: missing <WebComic> root element.\n" unless $root;

    # Collect reusable textual variables, keyed by their Key attribute.
    my %variables;
    for my $var ( $root->find('Variables > Variable')->each ) {
        my $key = $var->attr('Key');
        next unless defined $key;
        $variables{$key} = $var->attr('Value') // '';
    }

    my @urls;
    for my $image ( $root->find('Images > Image')->each ) {

        # Url is the only supported PageLinkType (and the default when omitted).
        my $type = $image->attr('PageLinkType');
        next if defined($type) && lc($type) ne 'url';

        my $url = $image->attr('Url');
        next unless defined($url) && length($url);

        # Substitute {Key} tokens with their variable values.
        $url =~ s/\{([^}]+)\}/ defined $variables{$1} ? $variables{$1} : "{$1}" /ge;

        my @expanded = expand_cbw_range($url);
        if ( scalar(@urls) + scalar(@expanded) > MAX_CBW_PAGES ) {
            die "CBW file exceeds maximum allowed page count (" . MAX_CBW_PAGES . ").\n";
        }
        push @urls, @expanded;
    }

    die "No image URLs found in CBW file.\n" unless @urls;
    return @urls;
}

# expand_cbw_range($url)
# Expands the [format:a-b] range syntax in a single CBW image URL into a list of URLs.
# format is a number-format string ("0", "00"...) giving the zero-padding width.
# e.g. "http://cdn/[00:8-11].jpg" -> 08.jpg, 09.jpg, 10.jpg, 11.jpg
# URLs without a range are returned unchanged as a single-element list.
sub expand_cbw_range ($url) {

    # Non-greedy prefix so the FIRST [format:N-M] is expanded when a URL
    # contains more than one bracket pair (unlikely in practice, but correct).
    if ( $url =~ /^(.*?)\[([^:\]]*):(\d+)-(\d+)\](.*)$/ ) {
        my ( $prefix, $format, $start, $end, $suffix ) = ( $1, $2, $3, $4, $5 );

        my $count = abs( $end - $start ) + 1;
        if ( $count > MAX_CBW_RANGE ) {
            die "CBW range [$start-$end] exceeds maximum allowed expansion (" . MAX_CBW_RANGE . ").\n";
        }

        my $width = length($format);
        my @expanded;

        # Ranges can run in either direction.
        my @range = $start <= $end ? ( $start .. $end ) : reverse( $end .. $start );
        for my $n (@range) {
            push @expanded, $prefix . sprintf( "%0*d", $width, $n ) . $suffix;
        }
        return @expanded;
    }

    return ($url);
}

# parse_cbw_urls($file)
# Reads a CBW file from disk and returns its ordered list of page image URLs.
sub parse_cbw_urls ($file) {

    # Memorize parsed URL lists by file path so that extract_single_file
    # (called once per page) doesn't re-read/re-parse the XML every time.
    state %url_cache;

    if ( !exists $url_cache{$file} && scalar( keys %url_cache ) >= MAX_CBW_URL_CACHE ) {
        %url_cache = ();
    }

    return @{ $url_cache{$file} //= do {
        open_path_or_die( my $fh, '<:raw', $file );
        my $xml = do { local $/; <$fh> };
        close($fh);
        [ parse_cbw_xml($xml) ];
    } };
}

# Derives a synthetic page filename for a CBW page from its 1-based index and source URL.
# The extension is taken from the URL (stripping any query/fragment), defaulting to jpg.
# The index is zero-padded so the reader's natural sort keeps pages in XML order.
sub cbw_page_name ( $index, $url, $total ) {

    my $ext = "jpg";
    ( my $clean = $url ) =~ s/[?#].*$//;
    if ( $clean =~ /\.([A-Za-z0-9]+)$/ ) {
        $ext = lc($1);
    }

    my $width = length("$total");
    return sprintf( "%0*d.%s", $width, $index, $ext );
}

sub _is_safe_cbw_content_type ($content_type) {
    return 1 unless defined $content_type && length($content_type);
    my $ct = lc($content_type);
    $ct =~ s/;.*$//;
    $ct =~ s/^\s+|\s+$//g;
    return 0 if $ct eq 'image/svg+xml';
    return 1 if $ct =~ m{\Aimage/} || $ct eq 'application/octet-stream';
    return 0;
}

# fetch_cbw_image($url)
# Downloads a single CBW page image and returns its raw bytes.
# The server proxies remote images so the rest of the stack (thumbnails, resizing, page cache)
# works unchanged. Callers (get_page_data) already cache the result, so each image is fetched once.
sub fetch_cbw_image ($url) {

    my $logger = get_logger( "Archive", "lanraragi" );

    state $ua = Mojo::UserAgent->new;

    # Prevent a hung or oversized remote server from blocking or exhausting memory.
    $ua->connect_timeout(10);
    $ua->request_timeout(30);
    $ua->max_response_size(MAX_CBW_IMAGE_SIZE);
    $ua->max_redirects(0);

    my $current_url = validate_outbound_url($url);
    my $headers     = { 'User-Agent' => 'Mozilla/5.0 (compatible; LANraragi CBW proxy)' };
    my $res;

    for my $hop ( 0 .. MAX_CBW_REDIRECTS ) {
        my $tx = $ua->get( $current_url => $headers );
        $res = $tx->result;

        if ( $res->is_redirect ) {
            die "Too many redirects fetching CBW image from $url\n" if $hop == MAX_CBW_REDIRECTS;
            my $loc = $res->headers->location;
            die "Redirect missing Location header for CBW image $current_url\n" unless defined $loc && length($loc);
            $current_url = validate_outbound_url( Mojo::URL->new($loc)->to_abs( Mojo::URL->new($current_url) )->to_string );
            next;
        }
        last;
    }

    die "Failed to fetch CBW image from $url: " . $res->code . " " . $res->message . "\n"
      unless $res->is_success;

    my $ct = $res->headers->content_type // '';
    die "Blocked non-image CBW response content-type '$ct' from $url\n"
      unless _is_safe_cbw_content_type($ct);

    return $res->body;
}

# Non-blocking CBW fetch helper for cbw_prefetch (follows validated redirects asynchronously).
sub _cbw_prefetch_fetch_p ( $ua, $url, $hops_left ) {
    my $safe_url = eval { validate_outbound_url($url) };
    return unless defined $safe_url;

    my $headers = { 'User-Agent' => 'Mozilla/5.0 (compatible; LANraragi CBW proxy)' };
    return $ua->get_p( $safe_url => $headers )->then(
        sub ($tx) {
            my $res = $tx->result;
            if ( $res->is_redirect && $hops_left > 0 ) {
                my $loc = $res->headers->location;
                return unless defined $loc && length($loc);
                my $next_url = Mojo::URL->new($loc)->to_abs( Mojo::URL->new($safe_url) )->to_string;
                return _cbw_prefetch_fetch_p( $ua, $next_url, $hops_left - 1 );
            }
            return unless $res->is_success;
            return unless _is_safe_cbw_content_type( $res->headers->content_type // '' );
            return $res->body;
        }
    );
}

# cbw_prefetch($archive, $id, $current_path, $count)
# After a CBW page is served, prefetch the next $count pages into PageCache asynchronously
# so they are instant cache hits on forward navigation without blocking the event loop.
sub cbw_prefetch ( $archive, $id, $current_path, $count = 3 ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    # Get the full page list (cached by state %url_cache since get_filelist calls parse_cbw_urls)
    my @pages = get_filelist( $archive, $id );
    my @urls  = parse_cbw_urls($archive);

    # Find the index of the currently requested page
    my $current_idx;
    for my $i ( 0 .. $#pages ) {
        if ( $pages[$i] eq $current_path ) { $current_idx = $i; last; }
    }
    return unless defined $current_idx;

    state $async_ua = Mojo::UserAgent->new;
    $async_ua->connect_timeout(10);
    $async_ua->request_timeout(30);
    $async_ua->max_response_size(MAX_CBW_IMAGE_SIZE);
    $async_ua->max_redirects(0);

    for my $offset ( 1 .. $count ) {
        my $idx = $current_idx + $offset;
        last if $idx > $#pages;

        my $path      = $pages[$idx];
        my $url       = $urls[$idx];
        my $cache_key = "page/$id/$path";

        # Skip if already in cache
        next if fetch($cache_key);

        $logger->debug("CBW prefetch (async): page $idx ($path) from $url");

        my $p = _cbw_prefetch_fetch_p( $async_ua, $url, MAX_CBW_REDIRECTS );
        next unless defined $p;

        $p->then(
            sub ($content) {
                if ( defined $content && length($content) ) {
                    put( $cache_key, $content );
                    $logger->debug("CBW prefetch OK: $cache_key");
                } else {
                    $logger->debug("CBW prefetch returned empty/rejected content for $url");
                }
            }
        )->catch(
            sub ($err) {
                $logger->debug("CBW prefetch failed for $url: $err");
            }
        );
    }
}

# use a resizer to make a thumbnail, height = 500px (view in index is 280px tall)
# If use_hq is true, highest-quality resizing will be used (if the resizer support different quality levels).
# If use_jxl is true, JPEG XL will be used instead of JPEG.
sub generate_thumbnail ( $data, $thumb_path, $use_hq, $use_jxl ) {
    my $quality = 50;
    $quality = 80 if $use_hq;

    my $resized = get_resizer()->resize_thumbnail( $data, $quality, $use_hq, $use_jxl ? "jxl" : "jpg" );
    if ( defined($resized) ) {
        open my $fh, '>:raw', $thumb_path or die "Cannot write to '$thumb_path': $!";
        print $fh $resized;
        close($fh);
    } else {
        my $logger = get_logger( "Archive", "lanraragi" );
        $logger->debug("Couldn't create thumbnail!");
    }
}

# Extracts a thumbnail from the specified archive ID and page. Returns the path to the thumbnail.
# Non-cover thumbnails land in a folder named after the ID.
# Specify $set_cover if you want the given page to be placed as the cover thumbnail instead.
# Thumbnails will be generated at low quality by default unless you specify use_hq=1.
sub extract_thumbnail ( $thumbdir, $id, $page, $set_cover, $use_hq ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    # JPG is used for thumbnails by default
    my $use_jxl = LANraragi::Model::Config->get_jxlthumbpages;
    my $format  = $use_jxl ? 'jxl' : 'jpg';

    # Another subfolder with the first two characters of the id is used for FS optimization.
    my $subfolder = substr( $id, 0, 2 );
    make_path("$thumbdir/$subfolder");

    my $redis = LANraragi::Model::Config->get_redis;
    my $file  = get_archive_path( $redis, $id );
    $redis->quit() unless $set_cover;

    # Get first image from archive using filelist
    my @filelist        = eval { get_filelist( $file, $id ) };
    if ( my $err = $@ ) {
        $redis->quit() if $set_cover;
        die $err;
    }
    my $requested_image = $filelist[ $page > 0 ? $page - 1 : 0 ];

    unless ($requested_image) {
        $redis->quit() if $set_cover;
        die "Requested image not found: $id page $page";
    }
    $logger->debug("Extracting thumbnail for $id page $page from $requested_image");

    # Extract requested image to temp dir if it doesn't already exist
    my $arcimg = eval { extract_single_file( $file, $requested_image ) };
    if ( my $err = $@ ) {
        $redis->quit() if $set_cover;
        die $err;
    }

    # For CBW archives, stash the downloaded bytes in PageCache so the
    # reader (get_page_data) hits cache instead of re-fetching from remote.
    if ( is_cbw($file) ) {
        put( "page/$id/$requested_image", $arcimg );
    }

    my $thumbname;
    unless ($set_cover) {

        # Non-cover thumbnails land in a dedicated folder.
        $thumbname = "$thumbdir/$subfolder/$id/$page.$format";
        make_path("$thumbdir/$subfolder/$id");
    } else {

        $thumbname = "$thumbdir/$subfolder/$id.$format";

        # For cover thumbnails, grab the SHA-1 hash for tag research.
        # That way, no need to repeat a costly extraction later.
        my $shasum = shasum_str( $arcimg, 1 );
        $logger->debug("Setting thumbnail hash: $shasum");
        $redis->hset( $id, "thumbhash", $shasum );
        $redis->quit();
    }

    # Thumbnail generation
    no warnings 'experimental::try';
    try {
        generate_thumbnail( $arcimg, $thumbname, $use_hq, $use_jxl );
    } catch ($e) {
        $logger->error("Thumbnail generation failed for archive '$file' entry '$requested_image' -> '$thumbname': $e");
        die $e;
    }

    return $thumbname;
}

#magical sort function used below
sub expand {
    my $file = shift;
    $file =~ s{(\d+)}{sprintf "%04d", $1}eg;
    return lc($file);
}

# Returns a list of all the files contained in the given archive with corresponding archive ID.
sub get_filelist ( $archive, $arcid ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    my @files = ();

    if ( is_cbw($archive) ) {

        # CBW files list remote page URLs in authoritative order.
        # We return synthetic page names (0001.jpg, 0002.png...) whose index maps back to the URL.
        # No cover/credit reordering here: the XML order is the intended reading order.
        my @urls  = parse_cbw_urls($archive);
        my $total = scalar @urls;

        for my $i ( 1 .. $total ) {
            push @files, cbw_page_name( $i, $urls[ $i - 1 ], $total );
        }

        return @files;
    }

    if ( is_pdf($archive) ) {

        # For pdfs, extraction returns images from 1.jpg to x.jpg, where x is the pdf pagecount.
        $archive = decode_utf8($archive);    # Decode path before passing it to VIPS
                                             # This SHOULD only read header data = fast
        my $pdf   = LANraragi::Utils::Vips::vips_image_new_from_file($archive);
        my $pages = LANraragi::Utils::Vips::vips_image_get_n_pages($pdf);

        for my $num ( 1 .. $pages ) {
            push @files, "$num.jpg";
        }
        LANraragi::Utils::Vips::unref_image($pdf);
    } else {

        my $r = Archive::Libarchive::ArchiveRead->new;
        $r->support_filter_all;
        $r->support_format_all;

        my $ret = $r->open_filename( $archive, 10240 );
        if ( $ret != ARCHIVE_OK ) {
            my $open_filename_errno  = $r->errno;
            my $open_filename_strerr = strerror($open_filename_errno);
            my $archive_exists       = -e $archive ? 'yes'    : 'no';
            my $archive_readable     = -r $archive ? 'yes'    : 'no';
            my $archive_size         = -e $archive ? ( -s _ ) : 'NA';
            my $open_filename_err =
              "Couldn't open archive '$archive' (id:$arcid, exists:$archive_exists; readable:$archive_readable; size:$archive_size)"
              . "libarchive: "
              . $r->error_string
              . " (errno $open_filename_errno: $open_filename_strerr)";
            $logger->error($open_filename_err);
            die $open_filename_err;
        }

        # Images matching the "Files to ignore" regex are not pages.
        my $ignored_re;
        my $ignored_pattern = LANraragi::Model::Config->get_ignoredfiles;
        if ( defined $ignored_pattern && $ignored_pattern ne '' ) {
            $ignored_re = eval { qr/$ignored_pattern/ };
            $logger->warn("Invalid regex in Exclude files in Archives, ignoring it: $@") unless defined $ignored_re;
        }

        my $e = Archive::Libarchive::Entry->new;
        my $apple_peek;
        while ( $r->next_header($e) == ARCHIVE_OK ) {

            my $filesize = ( $e->size_is_set eq 64 ) ? $e->size : 0;
            my $filename = $e->pathname;

            unless ( is_image($filename) ) {
                $r->read_data_skip;
                next;
            }

            if ( is_ignored_path( $filename, $ignored_re ) ) {
                $logger->debug("Ignoring $filename (matches excluded file regex");
                $r->read_data_skip;
                next;
            }

            if ( is_apple_signature_like_path($filename) ) {
                $apple_peek //= Archive::Libarchive::Peek->new( filename => $archive );
                if ( is_apple_signature( $apple_peek, $filename ) ) {
                    $r->read_data_skip;
                    next;
                }
            }

            push @files, $filename;
            $r->read_data_skip;
        }

    }

    @files = map { $_->[0] }          # Map back to only having the file
      sort { $a->[1] cmp $b->[1] }    # Sort by said expanded value
      map  { [ $_, expand($_) ] }     # Map to an array containing the file and the expanded/sprintf'd value we actually sort by
      @files;                         # List of files

    # Move front cover pages to the start of a gallery, and miscellaneous pages such as translator credits to the end.
    my @cover_pages  = grep { /^(?!.*(back|end|rear|recover|discover)).*cover.*/i } @files;
    my @credit_pages = grep { /^end_card_save_file|notes\.[^\.]*$|note\.[^\.]*$|^artist_info|credit|^999.*/i } @files;

    # Get all the leftover pages
    my %credit_hash = map  { $_ => 1 } @credit_pages;
    my %cover_hash  = map  { $_ => 1 } @cover_pages;
    my @other_pages = grep { !$credit_hash{$_} && !$cover_hash{$_} } @files;
    @files = ( @cover_pages, @other_pages, @credit_pages );

    # Return files
    return @files;
}

# is_apple_signature(peek, path)
# Uses libarchive::peek to check AppleDouble/AppleSingle magic.
# Returns 1 if the file header matches a known Apple fork format, else 0.
sub is_apple_signature ( $peek, $path ) {
    my $logger = get_logger( "Archive", "lanraragi" );
    unless ( defined $peek && defined $path ) {
        $logger->warn("path or peek are undefined. Skipping.");
        return 0;
    }

    $logger->debug("Checking Apple fork magic for: $path");
    my $data = eval { $peek->file($path) };
    if ( !$data ) {
        $logger->debug("Peek returned no data for $path; not ignoring by signature");
        return 0;
    }
    if ( length($data) < 8 ) {
        $logger->debug("Data too short (<8 bytes) for $path; not ignoring by signature");
        return 0;
    }

    my $prefix = substr( $data, 0, 8 );
    return 0 unless defined $prefix && length($prefix) >= 8;

    # https://ciderpress2.com/formatdoc/AppleSingle-notes.html
    # AppleSingle: 00 05 16 00, AppleDouble: 00 05 16 07; both big-endian
    my $is_applesingle = substr( $prefix, 0, 4 ) eq "\x00\x05\x16\x00";
    my $is_appledouble = substr( $prefix, 0, 4 ) eq "\x00\x05\x16\x07";

    if ($is_appledouble) {
        $logger->debug("AppleDouble magic matched for $path");
        return 1;
    }
    if ($is_applesingle) {
        $logger->debug("AppleSingle magic matched for $path");
        return 1;
    }

    $logger->debug("Apple fork magic not matched for $path");
    return 0;
}

# check if image file is garbage or should be ignored.
sub is_apple_signature_like_path ($path) {
    my $p = $path // '';
    return 1 if $p =~ m{(^|/)__MACOSX/};
    my ($name) = fileparse($p);
    return 1 if defined $name && $name =~ /^\._/;
    return 0;
}

# Check if the in-archive path matches the compiled "Exclude files in Archives" regex.
# An undefined regex matches nothing.
sub is_ignored_path ( $path, $regex ) {
    return 0 unless defined $regex;
    return ( ( $path // '' ) =~ $regex ) ? 1 : 0;
}

# Uses libarchive::peek to figure out if $archive contains $file.
# Returns the exact in-archive path of the file if it exists, undef otherwise.
sub is_file_in_archive ( $archive, $wantedname ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    if ( is_pdf($archive) ) {
        $logger->debug("$archive is a pdf, no sense looking for specific files");
        return;
    }

    if ( is_cbw($archive) ) {
        $logger->debug("$archive is a cbw, its pages are remote URLs with no in-archive files");
        return;
    }

    $logger->debug("Iterating files of archive $archive, looking for '$wantedname'");
    $Data::Dumper::Useqq = 1;

    my $peek = Archive::Libarchive::Peek->new( filename => $archive );
    my $found;
    my @files = $peek->files;

    for my $file (@files) {
        $logger->debug( "Found file " . Dumper($file) );
        my ( $name, $path, $suffix ) = fileparse( $file, qr/\.[^.]*/ );

        # If the end of the file contains $wantedname we're good
        if ( "$name$suffix" =~ /\Q$wantedname\E$/ ) {
            $logger->debug("OK!");
            $found = $file;
            last;
        }
    }

    return $found;
}

# Extract $file from $archive to $destination and returns the filesystem path it's extracted to.
# If the file doesn't exist in the archive, this will still create a file, but empty.
sub extract_single_file_to_file ( $archive, $filepath, $destination ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    # Guard against zip-slip / path traversal in archive entry names
    if (  !defined $filepath
        || $filepath eq ''
        || index( $filepath, "\0" ) >= 0
        || $filepath =~ m{\A[/\\]}
        || $filepath =~ m{\A[A-Za-z]:}
        || $filepath =~ m{\\}
        || $filepath =~ m{(?:\A|/)\.\.(?:/|\z)} ) {
        die "Refusing to extract unsafe archive entry path '$filepath'\n";
    }

    my $resolved_dest = abs_path($destination);
    die "Destination directory '$destination' does not exist\n"
      unless defined $resolved_dest && -d $resolved_dest;

    my $outfile = "$resolved_dest/$filepath";
    $logger->debug("Output for single file extraction: $outfile");

    # Remove file from $outfile and hand the full directory to make_path
    my ( $name, $path, $suffix ) = fileparse( $outfile, qr/\.[^.]*/ );
    make_path($path);

    my $resolved_path = abs_path($path);
    my $dest_prefix   = $resolved_dest =~ m{/\z} ? $resolved_dest : "$resolved_dest/";
    unless ( defined $resolved_path && ( $resolved_path eq $resolved_dest || index( $resolved_path, $dest_prefix ) == 0 ) ) {
        die "Refusing to extract archive entry outside destination directory: '$filepath'\n";
    }

    my $contents = extract_single_file( $archive, $filepath );

    open( my $fh, '>:raw', $outfile )
      or die "Could not open file '$outfile' $!";
    print $fh $contents;
    close $fh;

    return $outfile;
}

sub extract_single_file ( $archive, $filepath ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    # Remove file from $outfile and hand the full directory to make_path
    if ( is_cbw($archive) ) {

        # CBW page names are synthetic (0001.jpg...); the leading digits are the 1-based index into the URL list.
        my ($index) = $filepath =~ /\A(\d+)(?:\.[A-Za-z0-9]+)?\z/;
        die "Invalid CBW page name '$filepath'\n" unless defined $index && $index >= 1;

        my @urls = parse_cbw_urls($archive);
        my $url  = $urls[ $index - 1 ];
        die "CBW page $index is out of range (archive has " . scalar(@urls) . " pages)\n" unless defined $url;

        $logger->debug("Fetching CBW page $index from $url");
        return fetch_cbw_image($url);
    }

    if ( is_pdf($archive) ) {

        # For pdfs the filenames are always <1-based page>.jpg
        my ($page) = $filepath =~ /\A([1-9]\d*)\.jpg\z/;
        die "Invalid PDF page name '$filepath'\n" unless defined $page;

        # Decode path before passing it to VIPS
        $archive = decode_utf8($archive);
        my $pdf_page = LANraragi::Utils::Vips::pdfload_page_dpi( $archive, $page - 1, 200 );

        # This is a bit Rube Goldberg, but the rest of the stack assumes that this function returns image file data...
        my $buf = LANraragi::Utils::Vips::write_to_buffer( $pdf_page, ".jpg", 80 );
        LANraragi::Utils::Vips::unref_image($pdf_page);
        return $buf;
    } else {

        my $contents = "";
        my $peek     = Archive::Libarchive::Peek->new( filename => $archive );

        # Callers hand us the page name either as a decoded string or as raw
        # bytes, and archives written without the UTF-8 flag store whatever the
        # creating tool had. libarchive only accepts bytes: a decoded string
        # makes the XS call die with "Wide character in subroutine entry", which
        # used to abort the whole request before the fallback could run. Try
        # each plausible encoding and keep the one that names an actual entry.
        for my $candidate ( $filepath, encode_utf8($filepath), redis_encode($filepath) ) {
            $contents = eval { $peek->file($candidate) };
            last if defined $contents;
        }

        if ( defined($contents) ) {
            $logger->debug("Found file $filepath in archive $archive");
        }

        return $contents;
    }
}

# Variant for plugins.
# Extracts the file to a folder in /temp/plugin.
sub extract_file_from_archive ( $archive, $filename ) {

    my $path = get_temp . "/plugin";
    mkdir $path;

    my $tmp = tempdir( DIR => $path, CLEANUP => 1 );
    return extract_single_file_to_file( $archive, $filename, $tmp );
}

1;
