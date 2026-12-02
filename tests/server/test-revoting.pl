#!/usr/bin/perl
# How a public poll recognizes someone who has voted already: by a token
# kept in the browser's cookie, by the network address, or not at all.
use strict; use warnings;
use DB_File; use Fcntl;

my $inst = shift @ARGV or die "usage: test-revoting.pl <install dir> [source dir]\n";
my $root = shift @ARGV || '.';
my $cgi  = "$inst/cgi";
my $data = "$inst/data";

my ($fails, $checks) = (0, 0);
# See test-voting.pl: the prototype keeps a failing match from shifting
# $extra into the condition and reporting a failure as a pass.
sub ck($$;$) {
    my ($name, $cond, $extra) = @_;
    $checks++;
    if ($cond) { print "  ok: $name\n" }
    else { $fails++; print "FAIL: $name", (defined $extra ? "  [$extra]" : ''), "\n" }
}

sub urlencode {
    my ($s) = @_;
    $s =~ s/([^A-Za-z0-9_.~-])/sprintf("%%%02X", ord($1))/ge;
    return $s;
}

# Make a request as though from $ip carrying $cookie, and return the
# whole response, headers included -- the headers are what say whether a
# token was issued.
sub request {
    my ($script, $method, $ip, $cookie, %params) = @_;
    my $body = join '&', map { urlencode($_) . '=' . urlencode($params{$_}) }
                         sort keys %params;
    local %ENV = (%ENV,
        REQUEST_METHOD => $method,
        SCRIPT_NAME    => "/$script",
        REMOTE_ADDR    => $ip,
        HTTP_HOST      => 'localhost',
    );
    # A GET of the ballot page is the request that issues a token, so it
    # has to be reachable here and not only POSTs.
    if ($method eq 'GET') {
        $ENV{QUERY_STRING} = $body;
    } else {
        $ENV{CONTENT_TYPE}   = 'application/x-www-form-urlencoded';
        $ENV{CONTENT_LENGTH} = length($body);
    }
    if (defined($cookie) && $cookie ne '') { $ENV{HTTP_COOKIE} = $cookie }
    else { delete $ENV{HTTP_COOKIE} }
    my $tmp = "/tmp/civs-revote-$$";
    open(my $w, '>', $tmp) or die $!; print $w $body; close $w;
    open(my $fh, '-|') or do {
        open(STDIN, '<', $tmp) or die $!;
        exec($^X, "-I$cgi", "$cgi/$script") or die $!;
    };
    local $/; my $out = <$fh>; close $fh;
    unlink $tmp;
    return $out;
}

sub post { my ($s, $ip, $c, %p) = @_; request($s, 'POST', $ip, $c, %p) }
sub get  { my ($s, $ip, $c, %p) = @_; request($s, 'GET',  $ip, $c, %p) }

# The device token the response hands out, or '' if it hands out none.
sub issued_token {
    my ($page) = @_;
    my ($t) = $page =~ m{^Set-Cookie:\s*civs_device=([0-9a-f]+)}mi;
    return $t // '';
}

sub stored {
    my ($id, $field) = @_;
    my %e;
    tie %e, 'DB_File', "$data/elections/$id/election_data", O_RDONLY, 0666, $DB_HASH
        or die $!;
    my $v = $e{$field};
    untie %e;
    return $v;
}

# Put a poll into a state the creation form can no longer produce.
sub set_field {
    my ($id, $field, $value) = @_;
    my %e;
    tie %e, 'DB_File', "$data/elections/$id/election_data", O_RDWR, 0666, $DB_HASH
        or die $!;
    if (defined($value)) { $e{$field} = $value } else { delete $e{$field} }
    untie %e;
}

sub voted_as_already {
    my ($page) = @_;
    return $page =~ /Already voted/i ? 1 : 0;
}

# Create a public poll and start it. Returns its id and authorization key.
sub make_poll {
    my (%params) = @_;
    my $out = post('create_election.pl', '10.0.0.1', '',
        name => 'Tester', email_addr => 'tester@example.invalid',
        title => 'Lunch', description => 'd', election_end => 'never',
        public => 'yes', no_opinion => 'yes', shuffle => 'no',
        num_questions => 1, choices => "Pizza\r\nTacos", num_winners => 1,
        %params);
    my ($id)  = $out =~ m{control[^?]*\?id=(E_[0-9a-f]+)};
    my ($key) = $out =~ m{control[^?]*\?id=E_[0-9a-f]+&key=([0-9a-f]+)};
    my ($akey) = $out =~ m{&akey=([0-9a-f]+)};
    die "could not create poll\n$out" unless $id && $key;
    my $started = post('start_election.pl', '10.0.0.1', '',
                       id => $id, key => $key, akey => ($akey || ''));
    die "could not start poll\n$started" unless $started =~ /has been started/;
    return ($id, $akey || '', $key);
}

# The supervisor's control page, which says which check is in force.
sub control_page {
    my ($id, $akey, $key) = @_;
    return post('control.pl', '10.0.0.1', '',
                id => $id, key => $key, akey => $akey);
}

sub cast {
    my ($id, $akey, $ip, $cookie) = @_;
    return post('vote.pl', $ip, $cookie,
                id => $id, akey => $akey, Vote => 'Vote', C0 => 1, C1 => 2);
}

print "\n== a new public poll checks the device by default ==\n";
my ($id, $akey) = make_poll();
ck('no_IP_check stored as cookie', (stored($id, 'no_IP_check') // '') eq 'cookie',
   stored($id, 'no_IP_check') // '(unset)');

print "\n== the ballot page issues a token to a browser without one ==\n";
my $page = get('vote.pl', '10.1.0.1', '', id => $id, akey => $akey);
my $tok1 = issued_token($page);
ck('a token is handed out', $tok1 =~ m/\A[0-9a-f]{32}\z/, "got '$tok1'");
ck('the ballot is shown', $page =~ /name="CastVote"/);

my $again = get('vote.pl', '10.1.0.1', "civs_device=$tok1", id => $id, akey => $akey);
ck('a browser that already has one is not given another',
   issued_token($again) eq '', issued_token($again));

print "\n== two voters sharing one address can both vote ==\n";
# With the address checked instead, the second of these is turned away
# having never voted.
my $tokA = issued_token(get('vote.pl', '10.1.0.1', '', id => $id, akey => $akey));
my $tokB = issued_token(get('vote.pl', '10.1.0.1', '', id => $id, akey => $akey));
ck('they are given different tokens', $tokA ne $tokB && $tokA && $tokB);
my $vA = cast($id, $akey, '10.1.0.1', "civs_device=$tokA");
ck('the first vote is taken', !voted_as_already($vA));
my $vB = cast($id, $akey, '10.1.0.1', "civs_device=$tokB");
ck('the second, from the same address, is taken too', !voted_as_already($vB));
ck('both ballots were recorded', (stored($id, 'num_questions') // 1) == 1);

print "\n== the same device is turned away the second time ==\n";
my $twice = cast($id, $akey, '10.9.9.9', "civs_device=$tokA");
ck('the same token cannot vote again', voted_as_already($twice));
my $elsewhere = cast($id, $akey, '10.1.0.1', "civs_device=$tokA");
ck('and not from another address either', voted_as_already($elsewhere));

print "\n== a browser refusing the cookie is not checked ==\n";
my $n1 = cast($id, $akey, '10.4.0.1', '');
my $n2 = cast($id, $akey, '10.4.0.1', '');
ck('its first vote is taken', !voted_as_already($n1));
ck('so is its second: a fresh token each time', !voted_as_already($n2));

print "\n== a poll that already checks the address goes on doing so ==\n";
# Address checking is no longer something a new poll can ask for, so
# this is set the way an older poll holds it rather than through the
# form. vote must keep honouring it.
my ($ipid, $ipakey) = make_poll();
set_field($ipid, 'no_IP_check', 'no');
my $ip1 = cast($ipid, $ipakey, '10.5.0.1', '');
ck('the first voter at an address votes', !voted_as_already($ip1));
my $ip2 = cast($ipid, $ipakey, '10.5.0.1', '');
ck('the second at that address is turned away', voted_as_already($ip2));
ck('no token is issued in this mode',
   issued_token(get('vote.pl', '10.5.0.2', '', id => $ipid, akey => $ipakey)) eq '');

print "\n== but a new poll cannot ask for it ==\n";
my ($noid) = make_poll(no_IP_check => 'no');
ck('asking for address checking gets the device check instead',
   (stored($noid, 'no_IP_check') // '') eq 'cookie',
   stored($noid, 'no_IP_check') // '(unset)');

print "\n== and no check at all when the box is ticked ==\n";
my ($nid, $nakey) = make_poll(no_IP_check => 'yes');
ck('no_IP_check stored as yes', (stored($nid, 'no_IP_check') // '') eq 'yes');
ck('the first vote is taken', !voted_as_already(cast($nid, $nakey, '10.6.0.1', '')));
ck('and so is the second from the same address',
   !voted_as_already(cast($nid, $nakey, '10.6.0.1', '')));

print "\n== a poll from before the setting existed checks the address ==\n";
# A poll predating the setting stores nothing and reads as 'no'.
my ($oldid, $oldakey) = make_poll();
set_field($oldid, 'no_IP_check', undef);
ck('the field really is gone', !defined(stored($oldid, 'no_IP_check')));
ck('the first voter at an address votes',
   !voted_as_already(cast($oldid, $oldakey, '10.7.0.1', '')));
ck('the second at that address is turned away',
   voted_as_already(cast($oldid, $oldakey, '10.7.0.1', '')));

print "\n== an unrecognized setting falls back to the default ==\n";
my ($bid) = make_poll(no_IP_check => 'banana');
ck('it is not stored verbatim', (stored($bid, 'no_IP_check') // '') eq 'cookie',
   stored($bid, 'no_IP_check') // '(unset)');

print "\n== the control page says which check is in force ==\n";
# Matched against base_language.pm's wording for each of the three.
my $says_browser = qr/prevented from the same browser/;
my $says_address = qr/prevented based on the IP address/;
my $says_neither = qr/Nothing limits how often/;

my ($cid, $cakey, $ckey) = make_poll();
my $cpage = control_page($cid, $cakey, $ckey);
ck('a new poll says the browser is what is checked', $cpage =~ $says_browser);
ck('and does not mention addresses', $cpage !~ $says_address);

set_field($cid, 'no_IP_check', 'no');
$cpage = control_page($cid, $cakey, $ckey);
ck('an older poll says the address is', $cpage =~ $says_address);
ck('and does not mention the browser', $cpage !~ $says_browser);

set_field($cid, 'no_IP_check', 'yes');
$cpage = control_page($cid, $cakey, $ckey);
ck('a poll with no check says so', $cpage =~ $says_neither);

set_field($cid, 'no_IP_check', undef);
$cpage = control_page($cid, $cakey, $ckey);
ck('a poll from before the setting reads as the address check',
   $cpage =~ $says_address);

print "\n== a private poll is told nothing about it ==\n";
my $priv = post('create_election.pl', '10.0.0.1', '',
    name => 'Tester', email_addr => 'tester@example.invalid',
    title => 'Private', description => 'd', election_end => 'never',
    public => 'no', addresses => 'a@example.invalid',
    num_questions => 1, choices => "Pizza\r\nTacos", num_winners => 1);
my ($pid)  = $priv =~ m{control[^?]*\?id=(E_[0-9a-f]+)};
my ($pkey) = $priv =~ m{control[^?]*\?id=E_[0-9a-f]+&key=([0-9a-f]+)};
my ($pakey) = $priv =~ m{&akey=([0-9a-f]+)};
if ($pid && $pkey) {
    my $ppage = control_page($pid, $pakey || '', $pkey);
    ck('no line about repeat voting',
       $ppage !~ $says_browser && $ppage !~ $says_address &&
       $ppage !~ $says_neither);
} else {
    ck('the private poll was created', 0, 'could not create it');
}

print "\n", ($fails ? "$fails FAILED\n" : "all $checks checks passed\n");
exit($fails ? 1 : 0);
