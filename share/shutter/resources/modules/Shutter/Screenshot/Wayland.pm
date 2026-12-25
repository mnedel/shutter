###################################################
#
#  Copyright (C) 2021-2026 The Shutter Team
#
#  This file is part of Shutter.
#
#  Shutter is free software; you can redistribute it and/or modify
#  it under the terms of the GNU General Public License as published by
#  the Free Software Foundation; either version 3 of the License, or
#  (at your option) any later version.
#
#  Shutter is distributed in the hope that it will be useful,
#  but WITHOUT ANY WARRANTY; without even the implied warranty of
#  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#  GNU General Public License for more details.
#
#  You should have received a copy of the GNU General Public License
#  along with Shutter; if not, write to the Free Software
#  Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
#
###################################################

package Shutter::Screenshot::Wayland;

#Screenshots on Wayland are taken through org.freedesktop.portal.Screenshot
#(xdg-desktop-portal). A compositor does not let clients read the screen
#directly, so everything X11 specific (window lists, sections, menus, ...)
#is unavailable here.
#
#Notes on current portals (xdg-desktop-portal >= 1.20, GNOME >= 49):
# * A non-interactive screenshot needs a permission that is granted through
#   a system dialog. GNOME Shell only shows that dialog while the requesting
#   application owns the focused window, otherwise the request is answered
#   with response code 2. We therefore
#     - register Shutter's application id with the portal so the permission
#       is stored for (and the focus check is done against) "shutter" no
#       matter how Shutter was launched,
#     - ask for the permission while the main window is still visible
#       (see request_permission), and
#     - fall back to the desktop's interactive screenshot UI whenever a
#       non-interactive request is refused.
# * A request that is never answered must not block Shutter forever, so
#   non-interactive requests are guarded by a timeout.

use utf8;
use strict;
use warnings;

use Net::DBus;
use Net::DBus::Reactor;
use Net::DBus::Callback;

use Shutter::Screenshot::History;

use constant PORTAL_SERVICE => 'org.freedesktop.portal.Desktop';
use constant PORTAL_PATH    => '/org/freedesktop/portal/desktop';

#must match the basename of the installed desktop file (shutter.desktop)
use constant PORTAL_APP_ID => 'shutter';

#portal targets, see org.freedesktop.portal.Screenshot (AvailableTargets)
use constant TARGET_SCREEN        => 1;
use constant TARGET_WINDOW        => 2;
use constant TARGET_AREA          => 4;
use constant TARGET_ACTIVE_WINDOW => 8;

#seconds to wait for the answer to a non-interactive request
#(longer while the permission dialog may be waiting for the user)
use constant TIMEOUT_GRANTED => 20;
use constant TIMEOUT_DIALOG  => 120;

#results of _request
use constant REQ_OK        => 0;
use constant REQ_CANCELLED => 1;
use constant REQ_REFUSED   => 2;
use constant REQ_TIMEOUT   => 3;
use constant REQ_ERROR     => 4;

my $portal_initialized = 0;
my $app_id_registered  = 0;
my $supported_targets;

#--------------------------------------
# class level helpers
#--------------------------------------

#Wayland session? Checks the environment only, so it can be used before
#(and without) a Gdk display.
sub is_wayland_session {
	my $session_type = $ENV{XDG_SESSION_TYPE};

	#the user explicitly asked for the X11 backend, this still is a
	#Wayland session and the X server (XWayland) can't see native windows
	return 1 if defined $session_type && $session_type eq 'wayland';
	return 0 if defined $session_type && $session_type eq 'x11';

	#XDG_SESSION_TYPE is unset or something like 'tty' (e.g. a compositor
	#started by hand, sudo, a systemd user unit)
	return 1 if defined $ENV{WAYLAND_DISPLAY} && length $ENV{WAYLAND_DISPLAY};
	return 0;
}

#Connect to the portal once: register our application id and query the
#targets that can be captured without the desktop's interactive UI.
#Returns the bitmask of supported targets or undef if the portal doesn't
#tell (portal interface < version 3).
sub init_portal {
	return $supported_targets if $portal_initialized;
	$portal_initialized = 1;

	#The registration has to be the first call to the portal on this
	#connection. It fails harmlessly on older portals (no Registry) or
	#when no desktop file is installed (e.g. running from a git checkout).
	eval {
		my $registry = Net::DBus->find->get_service(PORTAL_SERVICE)->get_object(PORTAL_PATH, 'org.freedesktop.host.portal.Registry');
		$registry->Register(PORTAL_APP_ID, {});
		$app_id_registered = 1;
	};

	eval {
		$supported_targets =
			Net::DBus->find->get_service(PORTAL_SERVICE)->get_object(PORTAL_PATH)->as_interface('org.freedesktop.DBus.Properties')
			->Get('org.freedesktop.portal.Screenshot', 'AvailableTargets');
	};
	$supported_targets = undef if $@;

	return $supported_targets;
}

sub get_supported_targets {
	return init_portal();
}

sub is_app_id_registered {
	init_portal();
	return $app_id_registered;
}

#State of the "take screenshots without asking" permission:
#  'yes'     granted
#  'no'      denied by the user
#  'unset'   the user was not asked yet
#  'unknown' can't tell (our app id is not known to the portal, no store, ...)
sub permission_state {
	init_portal();
	return 'unknown' unless $app_id_registered;

	my $state = 'unknown';
	eval {
		my $store = Net::DBus->find->get_service('org.freedesktop.impl.portal.PermissionStore')
			->get_object('/org/freedesktop/impl/portal/PermissionStore', 'org.freedesktop.impl.portal.PermissionStore');
		my ($permissions) = $store->Lookup('screenshot', 'screenshot');
		$state = 'unset';
		if (ref $permissions eq 'HASH' && ref $permissions->{+PORTAL_APP_ID} eq 'ARRAY') {
			my $value = $permissions->{+PORTAL_APP_ID}->[0];
			$state = $value if defined $value && ($value eq 'yes' || $value eq 'no');
		}
	};
	if ($@) {

		#no entry at all means that nobody was asked yet
		$state = ($@ =~ /NotFound|No entry/i) ? 'unset' : 'unknown';
	}

	return $state;
}

#TRUE if a non-interactive screenshot is known to pop up the permission
#dialog first. The caller should then call request_permission while one of
#Shutter's windows is focused.
sub needs_permission_request {
	return permission_state() eq 'unset';
}

#Trigger the permission dialog by taking (and throwing away) a full screen
#screenshot. Has to be called while a Shutter window is focused.
#Returns TRUE if non-interactive screenshots are allowed afterwards.
sub request_permission {
	my ($code, $results) = _request(TIMEOUT_DIALOG, {});
	if ($code == REQ_OK) {
		_remove_result_file($results);
		return 1;
	}
	return 0;
}

#Send one request to the screenshot portal and wait for the answer.
#  $timeout  seconds, undef/0 waits until the user is done
#  $options  additional options for the Screenshot call (hash ref)
#Returns (REQ_* code, results hash ref or error text)
sub _request {
	my ($timeout, $options) = @_;

	init_portal();

	my ($code, $payload);

	eval {
		my $reactor = Net::DBus::Reactor->main;
		my $bus     = Net::DBus->find;
		my $service = $bus->get_service(PORTAL_SERVICE);
		my $portal  = $service->get_object(PORTAL_PATH, 'org.freedesktop.portal.Screenshot');

		my $sender = $bus->get_unique_name;
		$sender =~ s/^://;
		$sender =~ s/\./_/g;

		my $token = 'shutter' . $$ . int(rand(1_000_000_000));

		my ($response, $results);
		my $answered = 0;
		my $callback = sub {
			($response, $results) = @_;
			$answered = 1;
			$reactor->shutdown;
		};

		#subscribe before the call so the answer can't be missed
		my $request = $service->get_object(PORTAL_PATH . "/request/$sender/$token", 'org.freedesktop.portal.Request');
		my $signal  = $request->connect_to_signal(Response => $callback);

		my %call_options = (%{$options || {}}, handle_token => $token);
		my $request_path = $portal->Screenshot('', \%call_options);

		#old portals don't use the predicted object path
		if ($request->get_object_path ne $request_path) {
			$request->disconnect_from_signal(Response => $signal);
			$request = $service->get_object($request_path, 'org.freedesktop.portal.Request');
			$signal  = $request->connect_to_signal(Response => $callback);
		}

		my $timed_out = 0;
		my $timer;
		if ($timeout) {
			$timer = $reactor->add_timeout(
				$timeout * 1000,
				Net::DBus::Callback->new(
					method => sub {
						$timed_out = 1;
						$reactor->shutdown;
					}));
		}

		$reactor->run unless $answered;

		$reactor->remove_timeout($timer) if defined $timer;
		$request->disconnect_from_signal(Response => $signal);

		if ($answered) {
			if (!defined $response) {
				($code, $payload) = (REQ_ERROR, "Invalid response from XDG portal");
			} elsif ($response == 0) {
				($code, $payload) = (REQ_OK, $results);
			} elsif ($response == 1) {
				($code, $payload) = (REQ_CANCELLED, "Cancelled");
			} else {
				($code, $payload) = (REQ_REFUSED, "Response $response from XDG portal");
			}
		} elsif ($timed_out) {

			#withdraw the request, e.g. close a dialog nobody answered
			eval { $request->Close; };
			($code, $payload) = (REQ_TIMEOUT, "No response from XDG portal within $timeout seconds");
		} else {
			($code, $payload) = (REQ_ERROR, "Waiting for the XDG portal was interrupted");
		}
		1;
	} or do {
		my $error = $@ || 'unknown error';
		$error =~ s/\s+$//;
		($code, $payload) = (REQ_ERROR, "XDG portal: $error");
	};

	return ($code, $payload);
}

#local path of the file the portal stored the screenshot in
sub _result_path {
	my $results = shift;
	return undef unless ref $results eq 'HASH' && defined $results->{uri};

	#file:///path or file://host/path, the path is percent-encoded UTF-8
	my $uri = $results->{uri};
	return undef unless $uri =~ m{^file://[^/]*(/.*)$}s;
	my $path = $1;
	utf8::encode($path) if utf8::is_utf8($path);
	$path =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
	return $path;
}

sub _remove_result_file {
	my $path = _result_path(shift);
	unlink $path if defined $path && -f $path;
	return;
}

#--------------------------------------
# object interface (same as the X11 screenshooters)
#--------------------------------------

#Object wrapper around the portal so captures can be repeated
#(e.g. via the redoshot/F5 shortcut) just like the X11 screenshooters.
sub new {
	my $class = shift;
	my $self  = {
		_sc          => shift,
		_interactive => shift,    # TRUE: the portal can't capture the target on its own, use the desktop's screenshot UI
		_target      => shift,    # capture mode (TARGET_*) to send to the portal
		_monitor     => shift,    # undef captures the whole desktop
	};
	$self->{_interactive} = $self->{_interactive} ? 1 : 0;

	# Fall back to fullscreen
	$self->{_target} = TARGET_SCREEN unless defined $self->{_target};

	$self->{_gdk_screen} = Gtk3::Gdk::Screen::get_default();

	bless $self, $class;
	return $self;
}

sub redo_capture {
	my $self = shift;
	return 3 unless defined $self->{_history};
	return $self->xdg_portal;
}

sub get_history {
	my $self = shift;
	return $self->{_history};
}

sub get_error_text {
	my $self = shift;
	return $self->{_error_text};
}

sub get_action_name {
	my $self = shift;
	return $self->{_action_name};
}

#TRUE if the last capture went through the desktop's interactive UI
sub was_interactive {
	my $self = shift;
	return $self->{_was_interactive};
}

#Take the screenshot.
#Returns a pixbuf or an error code (see Shutter::Screenshot::Error)
sub xdg_portal {
	my $self = shift;
	my $d    = $self->{_sc}->get_gettext;

	$self->{_error_text}      = undef;
	$self->{_was_interactive} = 0;

	my ($code, $payload);

	#A plain call (no options) captures all screens without any UI. Other
	#targets can only be requested from portals that announce them,
	#everything else needs the desktop's interactive UI.
	my $non_interactive = !$self->{_interactive} || $self->{_target} == TARGET_SCREEN;

	if ($non_interactive && permission_state() ne 'no') {
		my %options;
		unless ($self->{_interactive}) {
			$options{interactive} = Net::DBus::dbus_boolean(0);
			$options{target}      = Net::DBus::dbus_uint32($self->{_target});
		}
		my $timeout = permission_state() eq 'yes' ? TIMEOUT_GRANTED : TIMEOUT_DIALOG;
		($code, $payload) = _request($timeout, \%options);
		print "xdg portal: non-interactive request finished with code $code\n" if $self->{_sc}->get_debug;
	} else {
		$code = REQ_REFUSED;
	}

	#not allowed (or not able) to capture silently, let the user do it
	#with the desktop's own screenshot UI
	if ($code == REQ_REFUSED || $code == REQ_TIMEOUT) {
		print "xdg portal: falling back to an interactive request\n" if $self->{_sc}->get_debug && $non_interactive;
		$self->{_was_interactive} = 1;
		($code, $payload) = _request(undef, {interactive => Net::DBus::dbus_boolean(1)});
	}

	#a history marker makes this capture repeatable through redoshot
	$self->{_history} = Shutter::Screenshot::History->new($self->{_sc});

	#user aborted
	return 5 if $code == REQ_CANCELLED;

	if ($code != REQ_OK) {
		$self->{_error_text} = $payload;
		return 9;
	}

	my $path = _result_path($payload);
	unless (defined $path) {
		$self->{_error_text} = "XDG portal returned no screenshot URI";
		return 9;
	}
	print "xdg portal: got temp file $path\n" if $self->{_sc}->get_debug;

	my $pixbuf = eval { Gtk3::Gdk::Pixbuf->new_from_file($path) };
	my $load_error = $@;
	unlink $path;
	unless ($pixbuf) {
		$load_error =~ s/\s+$// if $load_error;
		$self->{_error_text} = "Could not load the screenshot returned by the XDG portal" . ($load_error ? ": $load_error" : "");
		return 9;
	}

	#The interactive UI already lets the user pick a screen, only crop
	#when we got the whole desktop.
	if (defined $self->{_monitor} && !$self->{_was_interactive}) {
		$pixbuf = crop_to_monitor($pixbuf, $self->{_gdk_screen}, $self->{_monitor});
	}

	# get name
	if ($self->{_target} == TARGET_SCREEN) {
		if (defined $self->{_monitor} && !$self->{_was_interactive}) {
			$self->{_action_name} = $self->{_gdk_screen}->get_monitor_plug_name($self->{_monitor});
		}
		$self->{_action_name} = $d->get("Workspaces") unless defined $self->{_action_name};
	} elsif ($self->{_target} == TARGET_WINDOW || $self->{_target} == TARGET_ACTIVE_WINDOW) {
		$self->{_action_name} = $d->get("Window");
	} elsif ($self->{_target} == TARGET_AREA) {
		my $selection_text = $d->get("Selection");
		$self->{_action_name} = $selection_text . "_" . $pixbuf->get_width . "x" . $pixbuf->get_height;
	}

	return $pixbuf;
}

#The XDG portal always returns the whole desktop spanning every monitor. Crop
#that pixbuf down to a single monitor's area so users can capture just one.
sub crop_to_monitor {
	my ($pixbuf, $gdk_screen, $monitor) = @_;

	return $pixbuf unless defined $pixbuf && defined $gdk_screen && defined $monitor;
	return $pixbuf if $monitor < 0 || $monitor >= $gdk_screen->get_n_monitors;

	my $geo = $gdk_screen->get_monitor_geometry($monitor);
	return $pixbuf unless $geo;

	#Monitor geometry is in logical pixels while the portal captures device
	#pixels; derive the scale from the full desktop size to stay correct on HiDPI.
	my $screen_w = $gdk_screen->get_width  || $pixbuf->get_width;
	my $screen_h = $gdk_screen->get_height || $pixbuf->get_height;
	my $scale_x  = $pixbuf->get_width / $screen_w;
	my $scale_y  = $pixbuf->get_height / $screen_h;

	my $x = int($geo->{x} * $scale_x + 0.5);
	my $y = int($geo->{y} * $scale_y + 0.5);
	my $w = int($geo->{width} * $scale_x + 0.5);
	my $h = int($geo->{height} * $scale_y + 0.5);

	#clamp to the captured area
	$x = 0 if $x < 0;
	$y = 0 if $y < 0;
	$w = $pixbuf->get_width - $x  if $x + $w > $pixbuf->get_width;
	$h = $pixbuf->get_height - $y if $y + $h > $pixbuf->get_height;
	return $pixbuf if $w <= 0 || $h <= 0;

	my $cropped = Gtk3::Gdk::Pixbuf->new('rgb', $pixbuf->get_has_alpha, 8, $w, $h);
	$pixbuf->copy_area($x, $y, $w, $h, $cropped, 0, 0);
	return $cropped;
}

1;
