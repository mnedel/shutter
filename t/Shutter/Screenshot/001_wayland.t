use 5.010;
use strict;
use warnings;

use Gtk3;    # to escape warnings "Too late to run INIT block"
use Test::More;

require_ok("Shutter::Screenshot::Wayland");

subtest "is_wayland_session" => sub {
	my @cases = (

		# XDG_SESSION_TYPE, WAYLAND_DISPLAY, expected
		["wayland", "wayland-0", 1],
		["wayland", undef,       1],
		["x11",     undef,       0],
		["x11",     "wayland-0", 0],
		[undef,     "wayland-0", 1],
		["tty",     "wayland-1", 1],
		[undef,     undef,       0],
		[undef,     "",          0],
		["tty",     undef,       0],
	);

	foreach my $case (@cases) {
		my ($type, $display, $expected) = @$case;
		local %ENV = %ENV;
		delete @ENV{qw/XDG_SESSION_TYPE WAYLAND_DISPLAY/};
		$ENV{XDG_SESSION_TYPE} = $type    if defined $type;
		$ENV{WAYLAND_DISPLAY}  = $display if defined $display;

		my $got = Shutter::Screenshot::Wayland::is_wayland_session() ? 1 : 0;
		is($got, $expected, sprintf("XDG_SESSION_TYPE=%s WAYLAND_DISPLAY=%s", $type // 'undef', $display // 'undef'));
	}
};

subtest "result path" => sub {
	is(Shutter::Screenshot::Wayland::_result_path(undef), undef, "no results");
	is(Shutter::Screenshot::Wayland::_result_path({}),    undef, "no uri");
	is(Shutter::Screenshot::Wayland::_result_path({uri => "file:///tmp/Bildschirmfoto%20vom%202026.png"}), "/tmp/Bildschirmfoto vom 2026.png", "uri is unescaped");
	is(Shutter::Screenshot::Wayland::_result_path({uri => "file:///tmp/Sch%C3%B6n.png"}), "/tmp/Sch\xc3\xb6n.png", "path is returned as bytes");
	is(Shutter::Screenshot::Wayland::_result_path({uri => "https://example.org/a.png"}), undef, "only local files");
};

subtest "constructor" => sub {
	my $shooter = Shutter::Screenshot::Wayland->new(undef, 1, undef, undef);
	isa_ok($shooter, "Shutter::Screenshot::Wayland");
	is($shooter->{_target}, 1, "target falls back to full screen");
	is($shooter->redo_capture, 3, "nothing to redo before the first capture");
	is($shooter->get_error_text, undef, "no error text");
};

done_testing();
