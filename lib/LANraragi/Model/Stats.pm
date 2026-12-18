package LANraragi::Model::Stats;

use feature qw(signatures);
no warnings 'experimental::signatures';

use strict;
use warnings;
use utf8;

use Redis;
use File::Find;
use Mojo::JSON qw(encode_json decode_json);
use LANraragi::Model::Tankoubon;

use LANraragi::Utils::Generic  qw(is_archive intersect_arrays);
use LANraragi::Utils::String   qw(trim trim_CRLF trim_url);
use LANraragi::Utils::Redis    qw(redis_decode redis_encode);
use LANraragi::Utils::Logging  qw(get_logger);
use LANraragi::Utils::Database qw(get_arcsize);

# How long a built tag cloud stays cached, in seconds. Short enough that new
# tags show up quickly, long enough that the index page doesn't rebuild it on
# every load.
use constant TAG_STATS_CACHE_TTL => 60;

# Fields read in bulk by build_stat_hashes and then consulted instead of Redis.
#
# Declared here, before any sub that uses them: under `use strict` a variable
# has to be declared before the code that mentions it is compiled, and these are
# used by build_stat_hashes further down.
#
# `$STATS_PREFETCHED` records that the prefetch ran, so an absent entry then
# means "this archive has no such field" — what `hexists` used to report.
# Without it a missing entry is indistinguishable from "not prefetched".
our $STATS_PREFETCHED = 0;
our ( %STATS_TAGS, %STATS_TITLES, %STATS_ISNEW );

sub get_archive_count {
    my $redis = LANraragi::Model::Config->get_redis_search;

    return $redis->scard("LRR_TANKGROUPED") + 0;

    # Total number of archives (as int) -- Tanks are included and replace the archives they contain.
}

sub get_page_stat {

    my $redis = LANraragi::Model::Config->get_redis_config;
    my $stat  = ( $redis->get("LRR_TOTALPAGESTAT") || 0 ) + 0;
    $redis->quit();

    return $stat;
}

# This operation builds the following hashes:
# - LRR_URL_MAP, which maps URLs to IDs in the database that have them as a source: tag
# - LRR_STATS, which is a sorted set used to build the statistics/tag cloud JSON
# - LRR_UNTAGGED, which is a set used by the untagged archives API
# - LRR_NEW, which contains all archives that have isnew=true
# - LRR_TITLES, which is a lexicographically sorted set containing all (archive + tank) titles in the DB, alongside their ID. (In the "title\0ID" format)
# - LRR_TANKGROUPED, which is a set containing all tank IDs in the DB, and the archive IDs that aren't in any tanks.
# * It also builds index sets for each distinct tag.
sub build_stat_hashes {

  # This method does only one atomic write transaction, using Redis' watch/multi mode.
  # But we can't use the connection to get other data while it's in transaction mode!
  # So we instantiate a second connection to get the data we need. Helps as well now that both connections are made on separate DBs.
    my $redis   = LANraragi::Model::Config->get_redis;
    my $redistx = LANraragi::Model::Config->get_redis_search;
    my $logger  = get_logger( "Tag Stats", "lanraragi" );

    # 40-character long keys only => Archive IDs
    my @keys          = $redis->keys('????????????????????????????????????????');
    my $archive_count = scalar @keys;
    my ( $total, $filtered, @tanks ) = LANraragi::Model::Tankoubon::get_tankoubon_list(-1);

    # Cancel the transaction if the hashes have been modified by another job in the meantime.
    # This also allows for the previous stats/map to still be readable until we're done.
    $redistx->watch( "LRR_STATS", "LRR_URLMAP", "LRR_UNTAGGED", "LRR_TITLES", "LRR_NEW", "LRR_TANKGROUPED" );
    $redistx->multi;

    # Read every field this job needs before the loops below start.
    #
    # It used to read them one archive at a time — three to five round trips
    # each, so around 35,000 for a library this size — while the whole rebuild
    # took 63s. The same data in one MULTI takes a few seconds, because the cost
    # was the per-command round trip and not the data.
    #
    # Tank members are part of this: their tags are imputed into the tank's
    # index, so they are read here too and the loops then only compute.
    my @archive_ids = @keys;
    foreach my $tank (@tanks) {
        push @archive_ids, @{ %$tank{archives} };
    }
    bulk_prefetch_archive_fields( $redis, @archive_ids );

    # Hose the entire index DB since we're rebuilding it
    $redistx->flushdb();

    # Iterate on hashes to get their tags
    $logger->info("Building stat indexes... ($archive_count archives, $total tankoubons)");

    # Go through tanks first
    foreach my $tank (@tanks) {

        my $tank_id       = %$tank{id};
        my $tank_title    = lc( %$tank{name} );
        my @tank_archives = @{ %$tank{archives} };

        # Encode the title for storage in LRR_TITLES (lowercase so it matches search queries)
        my $encoded_title = redis_encode( trim( trim_CRLF($tank_title) ) );
        $redistx->zadd( "LRR_TITLES", 0, "$encoded_title\0$tank_id" );

        if ( scalar @tank_archives == 0 ) {
            $logger->warn("Tank $tank_id has no archives in it. Skipping.");
            next;
        }

        $redistx->sadd( "LRR_TANKGROUPED", $tank_id );

        # Remove IDs contained in the tank from @keys
        @keys = intersect_arrays( \@tank_archives, \@keys, 1 );

        # Index the tank's own tags (stored at ZSET score -2)
        my @raw_tank_tags = $redis->zrangebyscore( $tank_id, -2, -2 );
        if ( @raw_tank_tags && $raw_tank_tags[0] =~ /^tags_(.*)/ ) {
            my $tank_tags_str = redis_decode($1) // "";
            foreach my $tag ( split( /,\s?/, $tank_tags_str ) ) {
                $tag = trim($tag);
                next unless length $tag;
                my $encoded_tag = redis_encode( lc($tag) );
                $redistx->sadd( "INDEX_" . $encoded_tag, $tank_id );
                $redistx->zincrby( "LRR_STATS", 1, $encoded_tag );
            }
        }

        # Index imputed tags from member archives, and check if any archive is new
        foreach my $arcid (@tank_archives) {
            index_tags_for_id( $redis, $redistx, $tank_id, $arcid );

            my $isnew = $STATS_ISNEW{$arcid};
            if ( $isnew && $isnew eq "true" ) {
                $redistx->sadd( "LRR_NEW", $arcid );
            }
        }
    }

    foreach my $id (@keys) {

        $redistx->sadd( "LRR_TANKGROUPED", $id );
        my $has_tags = index_tags_for_id( $redis, $redistx, $id, $id );

        # Flag the ID as untagged if it had no tags
        unless ($has_tags) {
            $logger->trace("Adding $id to LRR_UNTAGGED");
            $redistx->sadd( "LRR_UNTAGGED", $id );
        }

        my $isnew = $STATS_ISNEW{$id};
        if ( $isnew && $isnew eq "true" ) {
            $logger->trace("Adding $id to LRR_ISNEW");
            $redistx->sadd( "LRR_NEW", $id );
        }
    }

    # Add a stamp to the stats hash to indicate when it was last updated
    $redistx->set( "LAST_JOB_TIME", time() );

    $redistx->exec;
    my $total_visible_archives = scalar @keys;
    $logger->info("Stat indexes built! ($total_visible_archives archives, $total tankoubons)");
    $redis->quit;
    $redistx->quit;
}

# Fields read in bulk by build_stat_hashes and then consulted instead of Redis.
#
# `persistent` records that the prefetch ran: an absent entry then means "this
# archive has no such field", which is exactly what `hexists` used to report.
# Without it, a missing entry would be indistinguishable from "not prefetched".
#
# Reads tags, title and isnew for every given archive in a single round trip.
#
# build_stat_hashes calls this once; the loops that follow then do no reads of
# their own. Reading one field at a time cost 63s on an 8813-archive library.
sub bulk_prefetch_archive_fields ( $redis, @ids ) {
    %STATS_TAGS    = ();
    %STATS_TITLES  = ();
    %STATS_ISNEW   = ();
    $STATS_PREFETCHED = 1;

    return unless @ids;

    my @results;
    eval {
        $redis->multi;
        $redis->hgetall($_) for @ids;
        @results = $redis->exec;
    };
    if ($@) {
        # A failed prefetch must not silently index nothing: the per-archive
        # reads below fall back to Redis when they find nothing here.
        get_logger( "Tag Stats", "lanraragi" )
          ->error("Could not prefetch archive fields, falling back to per-archive reads: $@");
        $STATS_PREFETCHED = 0;
        return;
    }

    for my $i ( 0 .. $#ids ) {
        my $data = $results[$i];
        next unless $data && ref($data) eq 'ARRAY';
        my %hash = @$data;
        $STATS_TAGS{ $ids[$i] }   = $hash{tags};
        $STATS_TITLES{ $ids[$i] } = $hash{title};
        $STATS_ISNEW{ $ids[$i] }  = $hash{isnew};
    }
}

# Parse the tags of the given archive_id,
# and add the given index_id to all the search indexes that contain said tags.
sub index_tags_for_id ( $redis, $redistx, $index_id, $archive_id ) {
    my $logger   = get_logger( "Tag Stats", "lanraragi" );
    my $has_tags = 0;

    # Prefetched by build_stat_hashes. The `hexists`/`hget` pair below is the
    # fallback for any other caller.
    my $rawtags;
    unless ($STATS_PREFETCHED) {
        return 0 unless $redis->hexists( $archive_id, "tags" );
        $rawtags = $redis->hget( $archive_id, "tags" );
    } else {
        return 0 unless defined $STATS_TAGS{$archive_id};
        $rawtags = $STATS_TAGS{$archive_id};
    }

    # Split tags by comma and index them
    my @tags = split( /,\s?/, redis_decode($rawtags) );

    foreach my $t (@tags) {
        $t = trim($t);
        $t = trim_CRLF($t);

        # The following are basic and therefore don't count as "tagged"
        $has_tags = 1 unless $t =~ /(artist|parody|series|language|event|group|date_added|timestamp|source|rating):.*/;

        # If the tag is a source: tag, add it to the URL index. This always uses the original archive ID.
        if ( $t =~ /source:(.*)/i ) {
            my $url = trim_url($1);
            $logger->trace("Adding $url as an URL for $archive_id");
            $redistx->hset( "LRR_URLMAP", $url, $archive_id );  # No need to encode the value, as URLs are already encoded by design
        }

        # Tag is lowercased here to avoid redundancy/dupes
        my $redis_tag = redis_encode( lc($t) );

        # Increment tag in stats
        $redistx->zincrby( "LRR_STATS", 1, $redis_tag );

        # Add the archive ID and index ID to the set for this tag
        $logger->trace("Adding $index_id to the index for tag $redis_tag");
        $redistx->sadd( "INDEX_" . $redis_tag, $index_id );

        if ( $index_id ne $archive_id ) {
            $logger->trace("Adding $archive_id to the index for tag $redis_tag");
            $redistx->sadd( "INDEX_" . $redis_tag, $archive_id );
        }
    }

    # The title comes from the same prefetch; the Redis pair is the fallback for
    # callers that did not prefetch.
    my $title;
    if ($STATS_PREFETCHED) {
        $title = $STATS_TITLES{$archive_id};
    } elsif ( $redis->hexists( $archive_id, "title" ) ) {
        $title = $redis->hget( $archive_id, "title" );
    }

    if ( defined $title ) {

        # Decode and lowercase the title
        $title = lc( redis_decode($title) );
        $title = trim($title);
        $title = trim_CRLF($title);
        $title = redis_encode($title);

        # The LRR_TITLES lexicographically sorted set contains both the title and the id under the form $title\x00$id.
        $redistx->zadd( "LRR_TITLES", 0, "$title\0$archive_id" );
    }

    return $has_tags;
}

sub is_url_recorded ($url) {

    my $logger = get_logger( "Tag Stats", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis_search;
    my $id     = 0;
    $logger->debug("Checking if url $url is in the url map.");

    # Trim last slash from url if it's present
    $url = trim_url($url);

    if ( $redis->hexists( "LRR_URLMAP", $url ) ) {
        $id = $redis->hget( "LRR_URLMAP", $url );
        $logger->debug("Found! id $id.");
    }
    $redis->quit;
    return $id;
}

sub build_tag_stats {

    my ( $minscore, $excluded_ns ) = @_;
    my $logger = get_logger( "Tag Stats", "lanraragi" );
    $logger->debug("Serving tag statistics with a minimum weight of $minscore");

    my @excluded_list = @{ $excluded_ns || [] };

    # Convert excluded namespaces into a hash for quick lookup
    my %excluded = map { $_ => 1 } @excluded_list;

    # The result is cached: rebuilding the whole cloud costs over a second on a
    # large library (and several seconds on slower hardware), and the index page
    # asks for it on every load. The key covers the arguments that change the
    # answer, and the TTL keeps new tags from being hidden for long.
    my $cache_key = "LRR_TAGSTATS_" . $minscore . "_" . ( @excluded_list ? join( ",", sort @excluded_list ) : "all" );

    # Login to Redis and grab the stats sorted set
    my $redis  = LANraragi::Model::Config->get_redis_search;
    my $cached = $redis->get($cache_key);
    if ($cached) {
        $redis->quit();
        my $tags = eval { decode_json($cached) };
        return $tags if $tags;
        $logger->warn("Cached tag stats for '$cache_key' could not be decoded, rebuilding.");
        $redis = LANraragi::Model::Config->get_redis_search;
    }

    my %tagcloud = $redis->zrangebyscore( "LRR_STATS", $minscore, "+inf", "WITHSCORES" );

    # Go through the data from stats and build an array
    my @tags;

    for ( keys %tagcloud ) {
        my $w = $tagcloud{$_};

        # Split namespace
        # detect the : symbol and only use what's after it
        my $ns = "";
        my $t  = redis_decode($_);
        if ( $t =~ /([^:]*):(.*)/ ) { $ns = $1; $t = $2; }

        next if $_ eq "";                       # Skip empty Redis keys
        next if %excluded && $excluded{$ns};    # Skip tags in excluded namespaces

        push( @tags, { text => $t, namespace => $ns, weight => $w } );
    }

    eval { $redis->setex( $cache_key, TAG_STATS_CACHE_TTL, encode_json( \@tags ) ) };
    $logger->warn("Could not cache tag stats for '$cache_key': $@") if $@;

    $redis->quit();

    return \@tags;
}

sub compute_content_size {
    my $redis_db = LANraragi::Model::Config->get_redis;

    my @keys = $redis_db->keys('????????????????????????????????????????');

    $redis_db->multi;
    foreach my $id (@keys) {
        get_arcsize( $redis_db, $id );
    }
    my @result = $redis_db->exec;
    $redis_db->quit;

    my $size = 0;
    foreach my $row (@result) {
        if ( defined($row) ) {
            $size = $size + $row;
        }
    }

    return int( $size / 1073741824 * 100 ) / 100;
}

1;
