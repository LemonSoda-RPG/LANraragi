package LANraragi::Utils::Login;

use strict;
use warnings;

use Digest::SHA qw(sha256);
use MIME::Base64 qw(encode_base64);

use Exporter 'import';
our @EXPORT_OK = qw(is_logged_in_api);

# Constant-time equality comparison using fixed-length SHA-256 digests.
sub _secure_eq {
    my ( $a, $b ) = @_;
    return 0 unless defined $a && defined $b;

    my $ha   = sha256($a);
    my $hb   = sha256($b);
    my $diff = 0;
    for my $i ( 0 .. 31 ) {
        $diff |= ord( substr( $ha, $i, 1 ) ) ^ ord( substr( $hb, $i, 1 ) );
    }
    return $diff == 0 ? 1 : 0;
}

# Check if an API is logged in.
sub is_logged_in_api {
    my $c = shift;

    # The API key is in the Authentication header.
    my $expected_key    = $c->LRR_CONF->get_apikey;
    my $expected_header = "Bearer " . encode_base64( $expected_key, "" );

    my $auth_header = $c->req->headers->authorization || "";

    # It can also be passed as a parameter. (Undocumented, mostly just meant for OPDS)
    my $param_key = $c->req->param('key') || '';

    return 1
        if ( $expected_key ne "" && _secure_eq( $auth_header, $expected_header ) )
        || ( $expected_key ne "" && $param_key ne "" && _secure_eq( $param_key, $expected_key ) )
        || $c->session('is_logged')
        || $c->LRR_CONF->enable_pass == 0;
    return 0;
}

1;
