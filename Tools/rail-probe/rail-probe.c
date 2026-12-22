/**
 * rail-probe: single-session RAIL/RDPGFX diagnostic probe built on libfreerdp3 +
 * freerdp-client3.
 *
 * Connects to a Windows RDS host in RemoteApp (RAIL) mode, launches --app, optionally
 * launches a second RemoteApp after a delay to prove multi-app support, and logs every
 * connection/RAIL/RDPGFX event it observes as JSON Lines to --out. Prints a summary JSON
 * object to stdout on exit.
 *
 * Modeled on FreeRDP's client/Sample (tf_freerdp.c / tf_channels.c) minimal client, plus
 * the RAIL channel wiring pattern from client/X11/xf_rail.c.
 *
 * Run it through Scripts/probe.sh, not directly: main() refuses (exit 78) unless that
 * launcher's handshake is present, because probe.sh is what clears the live-host boundary
 * gate first. See the "Launcher handshake" comment block just above main().
 */

#include <freerdp/config.h>

#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <time.h>
#include <unistd.h>

#include <freerdp/freerdp.h>
#include <freerdp/constants.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/utils/signal.h>
#include <freerdp/client/rail.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/channels/channels.h>

#include <winpr/crt.h>
#include <winpr/assert.h>
#include <winpr/synch.h>
#include <winpr/string.h>

/* ------------------------------------------------------------------------------------ */
/* Types                                                                                 */
/* ------------------------------------------------------------------------------------ */

typedef struct
{
	char* program;
	uint32_t execResult;
	uint32_t rawResult;
} probeExecResult;

typedef struct
{
	char name[64];
	uint64_t count;
} probeEventCount;

typedef struct
{
	char host[256];
	char user[256];
	char pass[256];
	char app[520];
	char second_exec[520];
	/* --second-delay / --duration, whole seconds. Validated in parse_args (parse_seconds_knob):
	 * 0..3600 and 1..3600; defaults 8 and 25. */
	int second_delay;
	int duration;
	bool no_hidef;
	bool decode;
	/* W3 lane F (ADR-0018 §2 lane F): the two knobs the 2x baseline recording turns. Zero =
	 * knob absent = the corresponding settings are never touched (today's behaviour, verbatim;
	 * Scripts/test-rail-probe-plan.sh pins the sequence). Values are validated in parse_args
	 * against the same wire domains MacdowsCore's ScaleAdvertisement uses. */
	uint32_t desktop_w;
	uint32_t desktop_h;
	uint32_t scale_desktop;
	uint32_t scale_device;
	/* R-6 lane G (adr/0019 §2 row G): --reconnect-leg <a>,<g>. leg1_seconds zero = knob absent =
	 * one leg, which is today's lifecycle verbatim (main's leg loop runs once). Otherwise leg 1
	 * runs leg1_seconds from its own ConnectSucceeded, then gap_seconds pass with no client
	 * context alive, then leg 2 runs on a NEW context, same settings plan, for `duration`.
	 * Validated in parse_args. With --second-exec the second ClientExecute is sent in leg 1 only
	 * (leg 2's context starts with second_exec_sent already true; see main's leg loop), and
	 * leg1_seconds must exceed --second-delay or parse_args refuses the pair. */
	uint32_t leg1_seconds;
	uint32_t gap_seconds;
	/* --print-plan: print the pre-connect settings sequence and exit before any context exists. */
	bool print_plan;
	char out_path[1024];
} probeConfig;

typedef struct
{
	uint32_t codecId;
	uint64_t count;
} probeCodecCount;

/* R-6 lane G (adr/0019 §2 row G): everything that outlives one leg's client context. With
 * --reconnect-leg one run is two connections, each on its own freshly created context (the
 * reconnect adr/0005 §4 defines: full teardown, then a new context, never the old one reused),
 * yet one --out file, one monotonic clock and one summary. So the log lock, t0 and every counter
 * the summary reads live here, once per process, and each leg's probeContext points at it.
 * Without the knob there is exactly one leg, and this is simply where those fields moved to.
 *
 * Never copied by value: log_lock is a pthread_mutex_t, and using a copy of one is undefined
 * (POSIX). It is initialised once, before leg 1's first event, and destroyed once, after the
 * last leg. t0 is set once too, so t_ms stays monotonic across the gap between the legs. */
typedef struct
{
	pthread_mutex_t log_lock;
	struct timespec t0;
	/* Raised by probe_leg_stop_signal from FreeRDP's SIGINT/SIGTERM cleanup chain; read by main
	 * before leg 2 may start. That function says why the gap needs it. */
	volatile sig_atomic_t stop_requested;

	uint64_t surface_command_count;
	probeCodecCount* codec_counts;
	size_t codec_counts_count;
	size_t codec_counts_cap;

	/* Bookkeeping for the final summary line, accumulated over every leg. */
	uint32_t* created_ids;
	size_t created_count;
	size_t created_cap;

	uint32_t* deleted_ids;
	size_t deleted_count;
	size_t deleted_cap;

	probeExecResult* exec_results;
	size_t exec_results_count;
	size_t exec_results_cap;

	probeEventCount* event_counts;
	size_t event_counts_count;
	size_t event_counts_cap;
} probeRun;

typedef struct
{
	/* MUST be first member: freerdp_client_context_new()/casts rely on this layout. */
	rdpClientContext common;

	probeConfig cfg;
	/* The run this leg belongs to (see probeRun). Set by main before the leg starts. */
	probeRun* run;

	/* Borrowed, set per leg: main owns the one --out file that every leg appends to. log_event
	 * writes through this per-context name, not through run -- EmitterContractTests locates
	 * log_event's two envelope templates by that exact spelling of the fprintf calls. */
	FILE* out;
	uint64_t connect_ms;
	/* Leg 1 (and a one-leg run) starts false; leg 2 of a --reconnect-leg run starts true, so the
	 * one send point in probe_main_loop never fires there (main's leg loop sets it). */
	bool second_exec_sent;
	/* Per leg: the seconds this leg lasts from its ConnectSucceeded (leg 1 of a --reconnect-leg
	 * run: leg1_seconds; every other leg: --duration), and whether probe_main_loop ended on that
	 * timer -- the one outcome after which leg 2 may start. */
	int leg_seconds;
	bool leg_timer_elapsed;

	/* Wired once the "rail" SVC channel connects. */
	RailClientContext* rail;
	pcRailServerHandshake orig_ServerHandshake;
	pcRailServerHandshakeEx orig_ServerHandshakeEx;

	/* Wired once the RDPGFX DVC connects. */
	pcRdpgfxMapSurfaceToWindow orig_MapSurfaceToWindow;
	pcRdpgfxMapSurfaceToScaledWindow orig_MapSurfaceToScaledWindow;
	pcRdpgfxResetGraphics orig_ResetGraphics;
	pcRdpgfxCapsAdvertise orig_CapsAdvertise; /* the SENDER slot, not a notification */
	pcRdpgfxCapsConfirm orig_CapsConfirm;
	pcRdpgfxSurfaceCommand orig_SurfaceCommand; /* only wrapped when --decode is given */
	/* ADR-0017 §4 row A2: raised by probe_on_channel_connected's --decode branch when the
	 * RDPGFX decode path is not installed; probe_main_loop turns it into a DecodePathRefused
	 * event and a non-zero result (the channel handler itself can only abort, not report). */
	BOOL decodePathRefused;
} probeContext;

/* Only the RDPGFX wrappers need this: gdi_graphics_pipeline_init() claims
 * RdpgfxClientContext::custom for its own rdpGdi* pointer, so we cannot smuggle our
 * context through there. This is a single-session CLI tool, so a global is fine. With
 * --reconnect-leg (R-6 lane G) one process holds two contexts, but never at the same time:
 * main points this at each leg's context before that leg starts and clears it once that
 * context is freed, so no GFX callback can write into a freed leg's context. */
static probeContext* g_probe = NULL;

/* ------------------------------------------------------------------------------------ */
/* Small utilities                                                                      */
/* ------------------------------------------------------------------------------------ */

static void json_escape(const char* in, char* out, size_t outsz)
{
	size_t o = 0;
	if (!in)
		in = "";
	if (outsz == 0)
		return;
	for (size_t i = 0; in[i] != '\0' && o + 2 < outsz; i++)
	{
		unsigned char c = (unsigned char)in[i];
		switch (c)
		{
			case '"':
			case '\\':
				out[o++] = '\\';
				out[o++] = (char)c;
				break;
			case '\n':
				out[o++] = '\\';
				out[o++] = 'n';
				break;
			case '\r':
				out[o++] = '\\';
				out[o++] = 'r';
				break;
			case '\t':
				out[o++] = '\\';
				out[o++] = 't';
				break;
			default:
				if (c < 0x20)
				{
					/* skip other control characters */
				}
				else
					out[o++] = (char)c;
				break;
		}
	}
	out[o] = '\0';
}

static uint64_t get_mono_ms(probeContext* p)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	int64_t sec = (int64_t)ts.tv_sec - (int64_t)p->run->t0.tv_sec;
	int64_t nsec = (int64_t)ts.tv_nsec - (int64_t)p->run->t0.tv_nsec;
	return (uint64_t)(sec * 1000 + nsec / 1000000);
}

static void get_tid_hex(char* buf, size_t n)
{
	unsigned long tid = (unsigned long)(uintptr_t)pthread_self();
	snprintf(buf, n, "0x%lx", tid);
}

static void bump_event_count(probeRun* run, const char* ev)
{
	for (size_t i = 0; i < run->event_counts_count; i++)
	{
		if (strcmp(run->event_counts[i].name, ev) == 0)
		{
			run->event_counts[i].count++;
			return;
		}
	}
	if (run->event_counts_count == run->event_counts_cap)
	{
		size_t newcap = run->event_counts_cap ? run->event_counts_cap * 2 : 16;
		probeEventCount* na = realloc(run->event_counts, newcap * sizeof(probeEventCount));
		if (!na)
			return;
		run->event_counts = na;
		run->event_counts_cap = newcap;
	}
	snprintf(run->event_counts[run->event_counts_count].name,
	         sizeof(run->event_counts[run->event_counts_count].name), "%s", ev);
	run->event_counts[run->event_counts_count].count = 1;
	run->event_counts_count++;
}

/* Logs one JSONL event. `fmt` (if non-NULL) is a printf format producing the extra JSON
 * fields (no surrounding braces/commas). Any string values interpolated via %s must
 * already be JSON-escaped by the caller (see json_escape above). */
static void log_event(probeContext* p, const char* ev, const char* fmt, ...)
{
	if (!p)
		return;

	char tidbuf[32];
	get_tid_hex(tidbuf, sizeof(tidbuf));
	uint64_t tms = get_mono_ms(p);

	char extra[4096] = { 0 };
	if (fmt)
	{
		va_list ap;
		va_start(ap, fmt);
		vsnprintf(extra, sizeof(extra), fmt, ap);
		va_end(ap);
	}

	pthread_mutex_lock(&p->run->log_lock);
	bump_event_count(p->run, ev);
	if (p->out)
	{
		if (extra[0] != '\0')
			fprintf(p->out, "{\"t_ms\":%llu,\"tid\":\"%s\",\"ev\":\"%s\",%s}\n",
			        (unsigned long long)tms, tidbuf, ev, extra);
		else
			fprintf(p->out, "{\"t_ms\":%llu,\"tid\":\"%s\",\"ev\":\"%s\"}\n",
			        (unsigned long long)tms, tidbuf, ev);
		fflush(p->out);
	}
	pthread_mutex_unlock(&p->run->log_lock);
}

static void track_window_id(uint32_t** arr, size_t* count, size_t* cap, uint32_t id)
{
	if (*count == *cap)
	{
		size_t newcap = *cap ? *cap * 2 : 16;
		uint32_t* na = realloc(*arr, newcap * sizeof(uint32_t));
		if (!na)
			return;
		*arr = na;
		*cap = newcap;
	}
	(*arr)[(*count)++] = id;
}

static void track_exec_result(probeRun* run, const char* program, uint32_t execResult,
                              uint32_t rawResult)
{
	if (run->exec_results_count == run->exec_results_cap)
	{
		size_t newcap = run->exec_results_cap ? run->exec_results_cap * 2 : 8;
		probeExecResult* na = realloc(run->exec_results, newcap * sizeof(probeExecResult));
		if (!na)
			return;
		run->exec_results = na;
		run->exec_results_cap = newcap;
	}
	run->exec_results[run->exec_results_count].program = strdup(program ? program : "");
	run->exec_results[run->exec_results_count].execResult = execResult;
	run->exec_results[run->exec_results_count].rawResult = rawResult;
	run->exec_results_count++;
}

/* Best-effort name for a WireToSurface1 codecId, from include/freerdp/channels/rdpgfx.h's
 * RDPGFX_CODECID enum. RDPGFX_CODECID_AV1 only exists when this FreeRDP build was
 * configured WITH_GFX_AV1 -- this build (per prefix/include/freerdp3/freerdp/config.h)
 * was not, so that arm is compiled out rather than referencing an undefined enumerator. */
static const char* codec_id_name(uint32_t id)
{
	switch (id)
	{
		case RDPGFX_CODECID_UNCOMPRESSED:
			return "UNCOMPRESSED";
#if defined(WITH_GFX_AV1)
		case RDPGFX_CODECID_AV1:
			return "AV1";
#endif
		case RDPGFX_CODECID_CAVIDEO:
			return "CAVIDEO";
		case RDPGFX_CODECID_CLEARCODEC:
			return "CLEARCODEC";
		case RDPGFX_CODECID_CAPROGRESSIVE:
			return "CAPROGRESSIVE";
		case RDPGFX_CODECID_PLANAR:
			return "PLANAR";
		case RDPGFX_CODECID_AVC420:
			return "AVC420";
		case RDPGFX_CODECID_ALPHA:
			return "ALPHA";
		case RDPGFX_CODECID_CAPROGRESSIVE_V2:
			return "CAPROGRESSIVE_V2";
		case RDPGFX_CODECID_AVC444:
			return "AVC444";
		case RDPGFX_CODECID_AVC444v2:
			return "AVC444v2";
		default:
			return "UNKNOWN";
	}
}

static void bump_codec_count(probeRun* run, uint32_t codecId)
{
	for (size_t i = 0; i < run->codec_counts_count; i++)
	{
		if (run->codec_counts[i].codecId == codecId)
		{
			run->codec_counts[i].count++;
			return;
		}
	}
	if (run->codec_counts_count == run->codec_counts_cap)
	{
		size_t newcap = run->codec_counts_cap ? run->codec_counts_cap * 2 : 8;
		probeCodecCount* na = realloc(run->codec_counts, newcap * sizeof(probeCodecCount));
		if (!na)
			return;
		run->codec_counts = na;
		run->codec_counts_cap = newcap;
	}
	run->codec_counts[run->codec_counts_count].codecId = codecId;
	run->codec_counts[run->codec_counts_count].count = 1;
	run->codec_counts_count++;
}

/* Renders {"<codecId>":<count>,...} into buf for the periodic CodecStats JSONL line. */
static void build_codec_counts_json(const probeRun* run, char* buf, size_t bufsz)
{
	size_t o = 0;
	int n = snprintf(buf + o, bufsz - o, "{");
	if (n > 0)
		o += (size_t)n;
	for (size_t i = 0; i < run->codec_counts_count && o < bufsz; i++)
	{
		n = snprintf(buf + o, bufsz - o, "%s\"%u\":%llu", i ? "," : "", run->codec_counts[i].codecId,
		             (unsigned long long)run->codec_counts[i].count);
		if (n > 0)
			o += (size_t)n;
	}
	if (o < bufsz)
		snprintf(buf + o, bufsz - o, "}");
}

/* ------------------------------------------------------------------------------------ */
/* CLI                                                                                   */
/* ------------------------------------------------------------------------------------ */

static void usage(const char* prog)
{
	printf("Usage: %s --host <host> --user <user> --app <exe-path> --out "
	       "<file.jsonl> [options]\n"
	       "\n"
	       "  --host <host>            RDP host (default: $WIN_HOST)\n"
	       "  --user <user>            RDP username (default: $WIN_USER)\n"
	       "                           Password is $WIN_PASS only — deliberately no --pass\n"
	       "                           flag, so it never appears in shell history or a\n"
	       "                           process listing (ps/argv is world-readable).\n"
	       "  --app <exe-path>         RemoteApp program to launch, e.g. 'C:\\\\Windows\\\\"
	       "System32\\\\winver.exe'\n"
	       "  --second-exec <exe-path> Launch a second RemoteApp after --second-delay seconds\n"
	       "  --second-delay <secs>    Delay before launching --second-exec (whole seconds, "
	       "0..3600; default: 8)\n"
	       "  --duration <secs>        Total session duration before clean disconnect (whole "
	       "seconds, 1..3600; default: 25)\n"
	       "  --no-hidef               Disable HiDefRemoteApp (FreeRDP_HiDefRemoteApp=FALSE)\n"
	       "  --decode                 Keep FreeRDP_DeactivateClientDecoding=FALSE (full GFX "
	       "decode path) and log per-codecId SurfaceCommand stats (CodecStats event every 50 "
	       "frames, codecCounts in the summary). Without this flag, decoding stays disabled "
	       "as before.\n"
	       "  --desktop <w>x<h>        Declare a remote desktop size (FreeRDP_DesktopWidth/Height, each "
	       "1..65535). Without it FreeRDP's own default is left untouched, as before.\n"
	       "  --scale <d>[,<v>]        Advertise DesktopScaleFactor d (100..500) and DeviceScaleFactor v "
	       "(100|140|180, default 100) in TS_UD_CS_CORE. Without it neither setting is touched, as "
	       "before.\n"
	       "  --reconnect-leg <a>,<g>  Two legs in one run: leg 1 for a seconds (1..3600) from its "
	       "ConnectSucceeded, a clean disconnect (no logoff), g seconds (0..3600) with no client context "
	       "alive, then leg 2 on a NEW client context, same settings plan, for --duration seconds. Both "
	       "values required. One --out file holds both legs (leg 2 starts at the second PreConnect); "
	       "--print-plan adds one 'reconnect-leg ...' line after the set lines. With --second-exec the second "
	       "launch happens in leg 1 only, and a must exceed --second-delay. "
	       "Without it: one connection, as before.\n"
	       "  --print-plan             Print the pre-connect settings sequence this configuration would "
	       "apply -- one 'set <FreeRDP_Key> = <value>' line each, in order -- and exit 0 without "
	       "connecting. --host/--user are still required; --app, --out and the password ($WIN_PASS) "
	       "may all be omitted on this path (--out is never opened, and the print sink never reads "
	       "a password either way).\n"
	       "  --out <file.jsonl>       JSON Lines event log output path\n"
	       "  --help                   Show this help and exit\n",
	       prog);
}

/* Strict "<w>x<h>": two decimal integers in 1..65535 joined by a lowercase x, nothing else.
 * Accepted-and-normalised spelling, documented rather than refused (same as window-smoke's
 * WINDOW_SMOKE_DECLARED_DESKTOP): leading zeros ("01024x0768") parse as the plain integers; the
 * plan prints the normalised value, so a run log copies that, not the knob's spelling. A sign
 * ("+1024"), whitespace, hex ("0x400") and exponents are refused by the digit-first rule. */
static bool parse_desktop_knob(const char* text, uint32_t* w, uint32_t* h)
{
	char* end = NULL;
	unsigned long a = 0;
	unsigned long b = 0;
	if (!text || !isdigit((unsigned char)text[0]))
		return false;
	a = strtoul(text, &end, 10);
	if (*end != 'x' || !isdigit((unsigned char)end[1]))
		return false;
	b = strtoul(end + 1, &end, 10);
	if (*end != '\0')
		return false;
	if (a < 1 || a > 65535 || b < 1 || b > 65535)
		return false;
	*w = (uint32_t)a;
	*h = (uint32_t)b;
	return true;
}

/* Strict "<d>[,<v>]": d in 100..500, v one of 100/140/180 (default 100) -- the wire domains
 * upstream's /scale-desktop and /scale-device accept, the same ones MacdowsCore's
 * ScaleAdvertisement pins (ADR-0018 §0 (f)). A trailing comma or any other junk is refused.
 * Leading zeros normalise as in parse_desktop_knob ("0200" is 200; the plan prints 200). */
static bool parse_scale_knob(const char* text, uint32_t* desktop, uint32_t* device)
{
	char* end = NULL;
	unsigned long d = 0;
	unsigned long v = 100;
	if (!text || !isdigit((unsigned char)text[0]))
		return false;
	d = strtoul(text, &end, 10);
	if (*end == ',')
	{
		if (!isdigit((unsigned char)end[1]))
			return false;
		v = strtoul(end + 1, &end, 10);
	}
	if (*end != '\0')
		return false;
	if (d < 100 || d > 500)
		return false;
	if (v != 100 && v != 140 && v != 180)
		return false;
	*desktop = (uint32_t)d;
	*device = (uint32_t)v;
	return true;
}

/* One whole-number field of a knob -- the one grammar --reconnect-leg (each half), --duration and
 * --second-delay share: a run of ASCII decimal digits starting at `text`, ended by `term` (the
 * separator that must follow it, or '\0' for a knob's last field), whose value lies in min..max.
 * Leading zeros normalise ("030" is 30, "08" is 8, never octal). A sign, whitespace, any other
 * character and an empty field are refused by the digit-first rule and the terminator check, and
 * an overlong run saturates strtoul at ULONG_MAX, above every max. On success *next (when given)
 * points at the terminator. */
static bool parse_decimal_field(const char* text, char term, unsigned long min, unsigned long max,
                                unsigned long* out, const char** next)
{
	char* end = NULL;
	unsigned long v = 0;
	if (!text || !isdigit((unsigned char)text[0]))
		return false;
	v = strtoul(text, &end, 10);
	if (*end != term || v < min || v > max)
		return false;
	*out = v;
	if (next)
		*next = end;
	return true;
}

/* R-6 lane G: strict "<a>,<g>", both halves required and each one parse_decimal_field -- a in
 * 1..3600 (leg 1's seconds; zero would be no leg at all), g in 0..3600 (the gap; zero is a
 * legitimate back-to-back reconnect). No default gap: the value belongs to the run's
 * pre-registration, not to this tool. A missing half, a trailing comma, a third field, a sign,
 * whitespace and hex are all refused; leading zeros normalise ("030,00" is 30,0, and the plan
 * prints the normalised values). */
static bool parse_reconnect_leg_knob(const char* text, uint32_t* leg1, uint32_t* gap)
{
	const char* comma = NULL;
	unsigned long a = 0;
	unsigned long g = 0;
	if (!parse_decimal_field(text, ',', 1, 3600, &a, &comma))
		return false;
	if (!parse_decimal_field(comma + 1, '\0', 0, 3600, &g, NULL))
		return false;
	*leg1 = (uint32_t)a;
	*gap = (uint32_t)g;
	return true;
}

/* --duration (1..3600) and --second-delay (0..3600): one parse_decimal_field over the whole
 * string, so it has the grammar and the 3600 ceiling of a --reconnect-leg half. Replaces the
 * bare atoi() that took "abc" as 0, "-5" as -5 and "25abc" as 25 without a word. Callers pass
 * 0 <= min <= max. */
static bool parse_seconds_knob(const char* s, int min, int max, int* out)
{
	unsigned long v = 0;
	if (!parse_decimal_field(s, '\0', (unsigned long)min, (unsigned long)max, &v, NULL))
		return false;
	*out = (int)v;
	return true;
}

/* Appends "--name" to buf, joined to whatever is already there with a "/" (matching the
 * historical "--host/--user/--app/--out" spelling) -- so the missing-argument messages below
 * can name exactly the flags that are actually absent instead of a fixed list (gate r1-A I-3:
 * the fixed list used to fire even when every flag on it was present, because it was really
 * reporting a still-required --pass that has no flag to name). `buf`/`bufsz` are always a
 * small stack array sized for the longest possible result, so a truncated write here is
 * unreachable rather than a real failure mode; silently doing nothing on overflow is enough. */
static void append_missing_arg(char* buf, size_t bufsz, size_t* off, const char* name)
{
	int n = snprintf(buf + *off, bufsz - *off, "%s%s", (*off == 0) ? "" : "/", name);
	if (n > 0 && (size_t)n < bufsz - *off)
		*off += (size_t)n;
}

static bool parse_args(int argc, char** argv, probeConfig* cfg)
{
	memset(cfg, 0, sizeof(*cfg));
	cfg->second_delay = 8;
	cfg->duration = 25;

	const char* envHost = getenv("WIN_HOST");
	const char* envUser = getenv("WIN_USER");
	const char* envPass = getenv("WIN_PASS");
	if (envHost)
		snprintf(cfg->host, sizeof(cfg->host), "%s", envHost);
	if (envUser)
		snprintf(cfg->user, sizeof(cfg->user), "%s", envUser);
	if (envPass)
		snprintf(cfg->pass, sizeof(cfg->pass), "%s", envPass);

	int i;
	for (i = 1; i < argc; i++)
	{
		const char* a = argv[i];

		if (strcmp(a, "--help") == 0)
		{
			usage(argv[0]);
			exit(0);
		}
		else if (strcmp(a, "--host") == 0)
		{
			if (++i >= argc)
				goto missing;
			snprintf(cfg->host, sizeof(cfg->host), "%s", argv[i]);
		}
		else if (strcmp(a, "--user") == 0)
		{
			if (++i >= argc)
				goto missing;
			snprintf(cfg->user, sizeof(cfg->user), "%s", argv[i]);
		}
		else if (strcmp(a, "--app") == 0)
		{
			if (++i >= argc)
				goto missing;
			snprintf(cfg->app, sizeof(cfg->app), "%s", argv[i]);
		}
		else if (strcmp(a, "--second-exec") == 0)
		{
			if (++i >= argc)
				goto missing;
			snprintf(cfg->second_exec, sizeof(cfg->second_exec), "%s", argv[i]);
		}
		else if (strcmp(a, "--second-delay") == 0)
		{
			if (++i >= argc)
				goto missing;
			if (!parse_seconds_knob(argv[i], 0, 3600, &cfg->second_delay))
			{
				fprintf(stderr, "Invalid value for --second-delay: '%s' (want whole seconds 0..3600)\n", argv[i]);
				usage(argv[0]);
				return false;
			}
		}
		else if (strcmp(a, "--duration") == 0)
		{
			if (++i >= argc)
				goto missing;
			if (!parse_seconds_knob(argv[i], 1, 3600, &cfg->duration))
			{
				fprintf(stderr, "Invalid value for --duration: '%s' (want whole seconds 1..3600)\n", argv[i]);
				usage(argv[0]);
				return false;
			}
		}
		else if (strcmp(a, "--no-hidef") == 0)
		{
			cfg->no_hidef = true;
		}
		else if (strcmp(a, "--decode") == 0)
		{
			cfg->decode = true;
		}
		else if (strcmp(a, "--desktop") == 0)
		{
			if (++i >= argc)
				goto missing;
			if (!parse_desktop_knob(argv[i], &cfg->desktop_w, &cfg->desktop_h))
			{
				fprintf(stderr, "Invalid value for --desktop: '%s' (want <w>x<h>, each 1..65535)\n", argv[i]);
				usage(argv[0]);
				return false;
			}
		}
		else if (strcmp(a, "--scale") == 0)
		{
			if (++i >= argc)
				goto missing;
			if (!parse_scale_knob(argv[i], &cfg->scale_desktop, &cfg->scale_device))
			{
				fprintf(stderr, "Invalid value for --scale: '%s' (want <d>[,<v>], d 100..500, v 100|140|180)\n", argv[i]);
				usage(argv[0]);
				return false;
			}
		}
		else if (strcmp(a, "--reconnect-leg") == 0)
		{
			if (++i >= argc)
				goto missing;
			if (!parse_reconnect_leg_knob(argv[i], &cfg->leg1_seconds, &cfg->gap_seconds))
			{
				fprintf(stderr, "Invalid value for --reconnect-leg: '%s' (want <a>,<g>, both required: a 1..3600 seconds of leg 1, g 0..3600 seconds of gap)\n", argv[i]);
				usage(argv[0]);
				return false;
			}
		}
		else if (strcmp(a, "--print-plan") == 0)
		{
			cfg->print_plan = true;
		}
		else if (strcmp(a, "--out") == 0)
		{
			if (++i >= argc)
				goto missing;
			snprintf(cfg->out_path, sizeof(cfg->out_path), "%s", argv[i]);
		}
		else
		{
			fprintf(stderr, "Unknown argument: %s\n", a);
			usage(argv[0]);
			return false;
		}
	}

	/* --reconnect-leg together with --second-exec is accepted (ADR-0021 L-B): the second
	 * ClientExecute is sent in leg 1 only. Leg 2 reads the window list the server re-sends on
	 * reconnect, so a new launch must not be mixed into it; main's leg loop starts leg 2's fresh
	 * context with second_exec_sent already true, which keeps probe_main_loop's one send point
	 * from firing there. --print-plan says so on its leg line.
	 *
	 * Fail closed when leg 1 cannot carry that launch (gate r1 I-1): the send waits --second-delay
	 * seconds from leg 1's ConnectSucceeded, and leg 1 ends leg1_seconds after it -- with
	 * leg1_seconds below the delay nothing is ever sent, and at equality the launch lands on the
	 * very disconnect. So leg 1 must outlast the delay (the default delay 8 counts too), on the
	 * plan path and the connect path alike (this check precedes both). */
	if (cfg->leg1_seconds > 0 && cfg->second_exec[0] != '\0' && cfg->leg1_seconds <= (uint32_t)cfg->second_delay)
	{
		fprintf(stderr, "--reconnect-leg leg 1 (%u s) must exceed --second-delay (%d s) when --second-exec is set\n",
		        (unsigned)cfg->leg1_seconds, cfg->second_delay);
		usage(argv[0]);
		return false;
	}

	if (cfg->print_plan)
	{
		/* --print-plan describes the pre-connect settings sequence and exits before any
		 * FreeRDP context, socket or --out file exists (main() returns before reaching any of
		 * that -- see the comment above probe_settings_plan). --app and --out are therefore not
		 * needed on this path and become optional; --host/--user stay required because
		 * probe_settings_plan's print sink never lists them (same as it always has -- they are
		 * applied outside the plan, in main(), on the connect path), so the only way this tool
		 * can report "which host/user would this run be" is by requiring them up front.
		 *
		 * gate r1-A I-3: --pass is NOT required on this path either, as of this change.
		 * probe_plan_print (the print sink fed to probe_settings_plan below) only ever reads
		 * item->boolValue/uint32Value/stringValue -- cfg->app is the only cfg field the plan
		 * touches -- and main()'s one cfg->pass read (FreeRDP_Password) sits on the connect
		 * path, after the `if (cfg.print_plan) return ...;` branch has already returned. Asking
		 * an operator for a live host's password just to print a plan that never looks at it
		 * was the actual bug: it reproduced the exact "exit 2, can't tell what's really
		 * missing" shape that tool m-1 was filed for, just one flag later. */
		if (!cfg->host[0] || !cfg->user[0])
		{
			char missing[32] = { 0 };
			size_t off = 0;
			if (!cfg->host[0])
				append_missing_arg(missing, sizeof(missing), &off, "--host");
			if (!cfg->user[0])
				append_missing_arg(missing, sizeof(missing), &off, "--user");
			fprintf(stderr,
			        "Missing required argument(s): %s (may come from WIN_HOST/WIN_USER env "
			        "vars); --print-plan does not require --app/--out/--pass\n",
			        missing);
			usage(argv[0]);
			return false;
		}
		return true;
	}

	if (!cfg->host[0] || !cfg->user[0] || !cfg->pass[0] || !cfg->app[0] || !cfg->out_path[0])
	{
		/* gate r1-A I-3: name exactly what is missing among the four flag-bearing arguments,
		 * instead of always printing the full "--host/--user/--app/--out" list (which used to
		 * fire, misleadingly, even when e.g. only --app was absent and the other three were
		 * all present -- see the case this replaces above). --pass has no flag to name (it is
		 * WIN_PASS-only, by design -- see usage()), so it is never added to that list; the
		 * `off == 0` fallback below is the one shape where --pass is the *only* thing missing
		 * and the four-item list would otherwise be empty. */
		char missing[64] = { 0 };
		size_t off = 0;
		if (!cfg->host[0])
			append_missing_arg(missing, sizeof(missing), &off, "--host");
		if (!cfg->user[0])
			append_missing_arg(missing, sizeof(missing), &off, "--user");
		if (!cfg->app[0])
			append_missing_arg(missing, sizeof(missing), &off, "--app");
		if (!cfg->out_path[0])
			append_missing_arg(missing, sizeof(missing), &off, "--out");
		if (off == 0)
		{
			fprintf(stderr, "Missing required argument: WIN_PASS (env-only, there is no --pass "
			                "flag; --host/--user/--app/--out are all present)\n");
		}
		else
		{
			fprintf(stderr,
			        "Missing required argument(s): %s (host/user/pass may come from "
			        "WIN_HOST/WIN_USER/WIN_PASS env vars; pass is env-only, there is no --pass "
			        "flag)\n",
			        missing);
		}
		usage(argv[0]);
		return false;
	}
	return true;

missing:
	fprintf(stderr, "Missing value for %s\n", argv[i - 1]);
	usage(argv[0]);
	return false;
}

/* ------------------------------------------------------------------------------------ */
/* RAIL window order vtable (context->update->window->*)                                */
/*                                                                                       */
/* Unlike the RAIL channel's Client-side/Server-side callbacks below, FreeRDP installs no */
/* default implementation for these -- only GUI clients (X11/Windows) wire them. So      */
/* there is no "original" to forward to; our logging handler *is* the whole handler.     */
/* ------------------------------------------------------------------------------------ */

static BOOL probe_window_common(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                                 const WINDOW_STATE_ORDER* windowState)
{
	probeContext* p = (probeContext*)context;
	char titleEsc[512] = { 0 };

	if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_TITLE)
	{
		char* title = rail_string_to_utf8_string(&windowState->titleInfo);
		if (title)
		{
			json_escape(title, titleEsc, sizeof(titleEsc));
			free(title);
		}
	}

	const bool isNew = (orderInfo->fieldFlags & WINDOW_ORDER_STATE_NEW) != 0;
	/* ADR-0018 U-5 step 1: the line carries the four RAIL resize margins (remote px). Two
	 * INDEPENDENT validity bits, exactly as libfreerdp/core/window.c reads them: Left/Right are
	 * valid when fieldFlags carries RESIZE_MARGIN_X 0x80, Top/Bottom when it carries
	 * RESIZE_MARGIN_Y 0x08000000 (gate w3-u5-step1 r1 I-1). Logged always so a 2x recording can
	 * say whether THICKFRAME margins scale with DPI. Decoded by MacdowsCore's
	 * WindowOrderPayload (absent in older recordings = 0); the key list is pinned verbatim by
	 * EmitterContractTests, so a change here is a contract change, made deliberately.
	 *
	 * W3 route B step 1 (2026-09-10): the line then ends with the two RAIL client-rectangle
	 * anchors, also remote px, also two INDEPENDENT validity bits read by the same parser:
	 * `clientOffsetX/Y` when fieldFlags carries CLIENT_AREA_OFFSET 0x4000 (update_read_window_state_order in window.c),
	 * `windowClientDeltaX/Y` when it carries WND_CLIENT_DELTA 0x8000 (same function). All
	 * four are SIGNED on the wire (Stream_Read_INT32), hence %d, not the %u the margins use.
	 *
	 * Why these four and not `clientAreaWidth/Height`: a census of the frozen corpus
	 * (ClientRectCorpusPinTests) found CLIENT_AREA_OFFSET and WND_CLIENT_DELTA on 142 of 202
	 * window orders -- every single WindowCreate -- and CLIENT_AREA_SIZE (0x10000) on ZERO of
	 * them. The server states where the client rectangle STARTS and never how big it is, so
	 * these two pairs are the whole of what a client-rect consumer could ever read.
	 *
	 * Logged always, exactly like the margins, so a 1x and a 2x recording can be compared.
	 * MEASUREMENT ONLY at this step: nothing in the client consumes the values yet. */
	log_event(p, isNew ? "WindowCreate" : "WindowUpdate",
	          "\"windowId\":%u,\"fieldFlags\":%u,\"windowOffsetX\":%d,\"windowOffsetY\":%d,"
	          "\"windowWidth\":%u,\"windowHeight\":%u,\"numVisibilityRects\":%u,"
	          "\"style\":%u,\"styleEx\":%u,\"show\":%u,\"title\":\"%s\","
	          "\"resizeMarginLeft\":%u,\"resizeMarginTop\":%u,\"resizeMarginRight\":%u,\"resizeMarginBottom\":%u,"
	          "\"clientOffsetX\":%d,\"clientOffsetY\":%d,\"windowClientDeltaX\":%d,\"windowClientDeltaY\":%d",
	          orderInfo->windowId, orderInfo->fieldFlags, windowState->windowOffsetX,
	          windowState->windowOffsetY, windowState->windowWidth, windowState->windowHeight,
	          windowState->numVisibilityRects, windowState->style, windowState->extendedStyle,
	          windowState->showState, titleEsc, windowState->resizeMarginLeft,
	          windowState->resizeMarginTop, windowState->resizeMarginRight,
	          windowState->resizeMarginBottom, windowState->clientOffsetX,
	          windowState->clientOffsetY, windowState->windowClientDeltaX,
	          windowState->windowClientDeltaY);

	if (isNew)
		track_window_id(&p->run->created_ids, &p->run->created_count, &p->run->created_cap,
		                orderInfo->windowId);

	return TRUE;
}

static BOOL probe_window_delete(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo)
{
	probeContext* p = (probeContext*)context;
	log_event(p, "WindowDelete", "\"windowId\":%u", orderInfo->windowId);
	track_window_id(&p->run->deleted_ids, &p->run->deleted_count, &p->run->deleted_cap,
	                orderInfo->windowId);
	return TRUE;
}

static BOOL probe_window_icon(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                               const WINDOW_ICON_ORDER* windowIcon)
{
	probeContext* p = (probeContext*)context;
	(void)windowIcon;
	log_event(p, "WindowIcon", "\"windowId\":%u", orderInfo->windowId);
	return TRUE;
}

static BOOL probe_window_cached_icon(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                                      const WINDOW_CACHED_ICON_ORDER* windowCachedIcon)
{
	probeContext* p = (probeContext*)context;
	(void)windowCachedIcon;
	log_event(p, "WindowCachedIcon", "\"windowId\":%u", orderInfo->windowId);
	return TRUE;
}

static BOOL probe_notify_icon_create(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                                      const NOTIFY_ICON_STATE_ORDER* notifyIconState)
{
	probeContext* p = (probeContext*)context;
	(void)notifyIconState;
	log_event(p, "NotifyIconCreate", "\"windowId\":%u,\"notifyIconId\":%u", orderInfo->windowId,
	          orderInfo->notifyIconId);
	return TRUE;
}

static BOOL probe_notify_icon_update(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                                      const NOTIFY_ICON_STATE_ORDER* notifyIconState)
{
	probeContext* p = (probeContext*)context;
	(void)notifyIconState;
	log_event(p, "NotifyIconUpdate", "\"windowId\":%u,\"notifyIconId\":%u", orderInfo->windowId,
	          orderInfo->notifyIconId);
	return TRUE;
}

static BOOL probe_notify_icon_delete(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo)
{
	probeContext* p = (probeContext*)context;
	log_event(p, "NotifyIconDelete", "\"windowId\":%u,\"notifyIconId\":%u", orderInfo->windowId,
	          orderInfo->notifyIconId);
	return TRUE;
}

static BOOL probe_monitored_desktop(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo,
                                     const MONITORED_DESKTOP_ORDER* monitoredDesktop)
{
	probeContext* p = (probeContext*)context;
	log_event(p, "MonitoredDesktop",
	          "\"fieldFlags\":%u,\"activeWindowId\":%u,\"numWindowIds\":%u",
	          orderInfo->fieldFlags, monitoredDesktop->activeWindowId,
	          monitoredDesktop->numWindowIds);

	/* Mirrors xf_rail_monitored_desktop(): once the remote desktop composition has
	 * finished (ARC_COMPLETED), send ClientInformation/ClientSystemParam/ClientExecute
	 * for the primary --app via the shared helper. */
	if ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_DESKTOP_ARC_COMPLETED) && p->rail)
	{
		UINT rc = client_rail_server_start_cmd(p->rail);
		log_event(p, "ClientRailServerStartCmd", "\"rc\":%u", (unsigned)rc);
	}

	return TRUE;
}

static BOOL probe_non_monitored_desktop(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo)
{
	probeContext* p = (probeContext*)context;
	(void)orderInfo;
	log_event(p, "NonMonitoredDesktop", NULL);
	return TRUE;
}

/* ------------------------------------------------------------------------------------ */
/* RAIL channel Server* handlers.                                                       */
/*                                                                                       */
/* ServerHandshake/ServerHandshakeEx DO have a real default (rail_server_handshake /     */
/* rail_server_handshake_ex, wired by the rail channel plugin itself at load time) that  */
/* we save and forward to. The rest (ServerExecuteResult, ServerSystemParam,             */
/* ServerLocalMoveSize, ServerMinMaxInfo, ServerZOrderSync, ServerGetAppIdResponse) have  */
/* no default at all (NULL until a client sets them) -- for those our logger *is* the    */
/* entire handler.                                                                       */
/* ------------------------------------------------------------------------------------ */

static UINT probe_rail_server_handshake(RailClientContext* context,
                                         const RAIL_HANDSHAKE_ORDER* handshake)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerHandshake", "\"buildNumber\":%u", handshake->buildNumber);
	if (p->orig_ServerHandshake)
		return p->orig_ServerHandshake(context, handshake);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_handshake_ex(RailClientContext* context,
                                            const RAIL_HANDSHAKE_EX_ORDER* handshakeEx)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerHandshakeEx", "\"buildNumber\":%u,\"railHandshakeFlags\":%u",
	          handshakeEx->buildNumber, handshakeEx->railHandshakeFlags);
	if (p->orig_ServerHandshakeEx)
		return p->orig_ServerHandshakeEx(context, handshakeEx);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_execute_result(RailClientContext* context,
                                              const RAIL_EXEC_RESULT_ORDER* execResult)
{
	probeContext* p = (probeContext*)context->custom;
	char exeEsc[512] = { 0 };
	char* exe = rail_string_to_utf8_string(&execResult->exeOrFile);
	if (exe)
	{
		json_escape(exe, exeEsc, sizeof(exeEsc));
		free(exe);
	}
	log_event(p, "ServerExecuteResult",
	          "\"flags\":%u,\"execResult\":%u,\"rawResult\":%u,\"exeOrFile\":\"%s\"",
	          execResult->flags, execResult->execResult, execResult->rawResult, exeEsc);
	track_exec_result(p->run, exeEsc, execResult->execResult, execResult->rawResult);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_system_param(RailClientContext* context,
                                            const RAIL_SYSPARAM_ORDER* sysparam)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerSystemParam", "\"param\":%u,\"params\":%u", sysparam->param,
	          sysparam->params);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_local_move_size(RailClientContext* context,
                                               const RAIL_LOCALMOVESIZE_ORDER* localMoveSize)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerLocalMoveSize",
	          "\"windowId\":%u,\"isMoveSizeStart\":%s,\"moveSizeType\":%u,\"posX\":%d,"
	          "\"posY\":%d",
	          localMoveSize->windowId, localMoveSize->isMoveSizeStart ? "true" : "false",
	          localMoveSize->moveSizeType, localMoveSize->posX, localMoveSize->posY);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_min_max_info(RailClientContext* context,
                                            const RAIL_MINMAXINFO_ORDER* minMaxInfo)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerMinMaxInfo",
	          "\"windowId\":%u,\"maxWidth\":%d,\"maxHeight\":%d,\"maxPosX\":%d,\"maxPosY\":%d,"
	          "\"minTrackWidth\":%d,\"minTrackHeight\":%d,\"maxTrackWidth\":%d,"
	          "\"maxTrackHeight\":%d",
	          minMaxInfo->windowId, minMaxInfo->maxWidth, minMaxInfo->maxHeight,
	          minMaxInfo->maxPosX, minMaxInfo->maxPosY, minMaxInfo->minTrackWidth,
	          minMaxInfo->minTrackHeight, minMaxInfo->maxTrackWidth, minMaxInfo->maxTrackHeight);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_zorder_sync(RailClientContext* context,
                                           const RAIL_ZORDER_SYNC* zorder)
{
	probeContext* p = (probeContext*)context->custom;
	log_event(p, "ServerZOrderSync", "\"windowIdMarker\":%u", zorder->windowIdMarker);
	return CHANNEL_RC_OK;
}

static UINT probe_rail_server_get_appid_response(RailClientContext* context,
                                                   const RAIL_GET_APPID_RESP_ORDER* getAppIdResp)
{
	probeContext* p = (probeContext*)context->custom;
	size_t wlen = 0;
	while (wlen < ARRAYSIZE(getAppIdResp->applicationId) && getAppIdResp->applicationId[wlen] != 0)
		wlen++;
	size_t utf8sz = 0;
	char* appId = ConvertWCharNToUtf8Alloc(getAppIdResp->applicationId, wlen, &utf8sz);
	char appIdEsc[512] = { 0 };
	if (appId)
	{
		json_escape(appId, appIdEsc, sizeof(appIdEsc));
		free(appId);
	}
	log_event(p, "ServerGetAppIdResponse", "\"windowId\":%u,\"applicationId\":\"%s\"",
	          getAppIdResp->windowId, appIdEsc);
	return CHANNEL_RC_OK;
}

/* ------------------------------------------------------------------------------------ */
/* RDPGFX wrapped callbacks.                                                             */
/*                                                                                       */
/* gdi_graphics_pipeline_init() (invoked via freerdp_client_OnChannelConnectedEventHandler)*/
/* installs real gdi_MapSurfaceToWindow/gdi_MapSurfaceToScaledWindow/gdi_ResetGraphics    */
/* handlers *and* claims RdpgfxClientContext::custom for its own rdpGdi*. We save those   */
/* function pointers, install our logging wrapper, and forward to the saved original --   */
/* we must NOT touch ::custom.                                                            */
/* ------------------------------------------------------------------------------------ */

static UINT probe_gfx_map_surface_to_window(RdpgfxClientContext* context,
                                             const RDPGFX_MAP_SURFACE_TO_WINDOW_PDU* pdu)
{
	probeContext* p = g_probe;
	log_event(p, "GfxMapSurfaceToWindow",
	          "\"surfaceId\":%u,\"windowId\":%llu,\"mappedWidth\":%u,\"mappedHeight\":%u",
	          pdu->surfaceId, (unsigned long long)pdu->windowId, pdu->mappedWidth,
	          pdu->mappedHeight);
	if (p->orig_MapSurfaceToWindow)
		return p->orig_MapSurfaceToWindow(context, pdu);
	return CHANNEL_RC_OK;
}

static UINT
probe_gfx_map_surface_to_scaled_window(RdpgfxClientContext* context,
                                        const RDPGFX_MAP_SURFACE_TO_SCALED_WINDOW_PDU* pdu)
{
	probeContext* p = g_probe;
	log_event(p, "GfxMapSurfaceToScaledWindow",
	          "\"surfaceId\":%u,\"windowId\":%llu,\"mappedWidth\":%u,\"mappedHeight\":%u,"
	          "\"targetWidth\":%u,\"targetHeight\":%u",
	          pdu->surfaceId, (unsigned long long)pdu->windowId, pdu->mappedWidth,
	          pdu->mappedHeight, pdu->targetWidth, pdu->targetHeight);
	if (p->orig_MapSurfaceToScaledWindow)
		return p->orig_MapSurfaceToScaledWindow(context, pdu);
	return CHANNEL_RC_OK;
}

static UINT probe_gfx_reset_graphics(RdpgfxClientContext* context,
                                      const RDPGFX_RESET_GRAPHICS_PDU* pdu)
{
	probeContext* p = g_probe;
	log_event(p, "GfxResetGraphics", "\"width\":%u,\"height\":%u,\"monitorCount\":%u",
	          pdu->width, pdu->height, pdu->monitorCount);
	if (p->orig_ResetGraphics)
		return p->orig_ResetGraphics(context, pdu);
	return CHANNEL_RC_OK;
}

/* Per-codec (WireToSurface1 codecId) frame counters -- only wired when --decode is given.
 * gdi_graphics_pipeline_init_ex() nulls RdpgfxClientContext::SurfaceCommand entirely when
 * FreeRDP_DeactivateClientDecoding is TRUE (the default, kept for a headless/low-risk probe),
 * so this hook only sees real traffic when --decode leaves DeactivateClientDecoding FALSE and
 * the full GFX decode path (gdi_SurfaceCommand) is active. */
static UINT probe_gfx_surface_command(RdpgfxClientContext* context,
                                       const RDPGFX_SURFACE_COMMAND* cmd)
{
	probeContext* p = g_probe;
	bump_codec_count(p->run, cmd->codecId);
	p->run->surface_command_count++;

	if (p->run->surface_command_count % 50 == 0)
	{
		char countsJson[2048];
		build_codec_counts_json(p->run, countsJson, sizeof(countsJson));
		log_event(p, "CodecStats", "\"counts\":%s", countsJson);
	}

	if (p->orig_SurfaceCommand)
		return p->orig_SurfaceCommand(context, cmd);
	return CHANNEL_RC_OK;
}

/* P1 (upgrade-gate drill 2026-09-drill-01 §7.2): the client's advertised capset list and
 * the server's negotiated answer, neither observable anywhere before this. One summary
 * event per session for the whole list -- NOT one event per capset -- so a capset-list
 * change between captures shows up in the upgrade gate as a single value difference
 * instead of a per-capset pairing cascade (the pre-registered ordinal-cascade trap that
 * dominated the 2026-09-01 live diff).
 *
 * Unlike the Map*-and-ResetGraphics hooks above, CapsAdvertise is the SENDER slot:
 * rdpgfx_on_open's rdpgfx_send_supported_caps builds the PDU and hands it to
 * context->CapsAdvertise, whose default is rdpgfx_send_caps_advertise_pdu -- the function
 * that actually puts the advertise on the wire (rdpgfx_main.c, assigned in init_plugin_cb). Failing to forward
 * would not lose a log line, it would silently break GFX negotiation for the whole
 * session; and when orig is somehow absent we mirror IFCALLRESULT's own default
 * (ERROR_BAD_CONFIGURATION) rather than pretend the advertise was sent. */
static UINT probe_gfx_caps_advertise(RdpgfxClientContext* context,
                                      const RDPGFX_CAPS_ADVERTISE_PDU* pdu)
{
	probeContext* p = g_probe;
	char sets[1024] = { 0 };
	size_t off = 0;
	for (UINT16 i = 0; pdu && pdu->capsSets && i < pdu->capsSetCount; i++)
	{
		int n = snprintf(sets + off, sizeof(sets) - off, "%s0x%08" PRIX32 ":0x%08" PRIX32,
		                 (i > 0) ? "," : "", pdu->capsSets[i].version, pdu->capsSets[i].flags);
		if (n < 0 || (size_t)n >= sizeof(sets) - off)
		{
			sets[off] = '\0'; /* drop the half-written pair -- short beats fake-complete */
			break;
		}
		off += (size_t)n;
	}
	log_event(p, "GfxCapsAdvertise", "\"capsSetCount\":%u,\"capsSets\":\"%s\"",
	          pdu ? (unsigned)pdu->capsSetCount : 0u, sets);
	if (p->orig_CapsAdvertise)
		return p->orig_CapsAdvertise(context, pdu);
	return ERROR_BAD_CONFIGURATION;
}

/* The receive half. Client-side upstream leaves this slot NULL (only the server half of
 * rdpgfx assigns it), so forwarding is a no-op today -- saved and forwarded anyway, same
 * defensive shape as every other hook here, in case a future upstream starts consuming
 * it. The negotiated capset is what SCALEDMAP_DISABLE reasoning needs pinned per session:
 * the flag only exists at 10.7+, so "what did the server pick" decides whether that
 * hypothesis is even in play. */
static UINT probe_gfx_caps_confirm(RdpgfxClientContext* context,
                                    const RDPGFX_CAPS_CONFIRM_PDU* pdu)
{
	probeContext* p = g_probe;
	uint32_t version = 0;
	uint32_t flags = 0;
	if (pdu && pdu->capsSet)
	{
		version = pdu->capsSet->version;
		flags = pdu->capsSet->flags;
	}
	log_event(p, "GfxCapsConfirm", "\"version\":\"0x%08" PRIX32 "\",\"flags\":\"0x%08" PRIX32 "\"",
	          version, flags);
	if (p->orig_CapsConfirm)
		return p->orig_CapsConfirm(context, pdu);
	return CHANNEL_RC_OK;
}

/* ------------------------------------------------------------------------------------ */
/* Channel connect/disconnect                                                            */
/* ------------------------------------------------------------------------------------ */

static void probe_on_channel_connected(void* context, const ChannelConnectedEventArgs* e)
{
	probeContext* p = (probeContext*)context;
	log_event(p, "ChannelConnected", "\"name\":\"%s\"", e->name);

	if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0)
	{
		RailClientContext* rail = (RailClientContext*)e->pInterface;
		p->rail = rail;
		rail->custom = p;

		rdpWindowUpdate* window = p->common.context.update->window;
		window->WindowCreate = probe_window_common;
		window->WindowUpdate = probe_window_common;
		window->WindowDelete = probe_window_delete;
		window->WindowIcon = probe_window_icon;
		window->WindowCachedIcon = probe_window_cached_icon;
		window->NotifyIconCreate = probe_notify_icon_create;
		window->NotifyIconUpdate = probe_notify_icon_update;
		window->NotifyIconDelete = probe_notify_icon_delete;
		window->MonitoredDesktop = probe_monitored_desktop;
		window->NonMonitoredDesktop = probe_non_monitored_desktop;

		p->orig_ServerHandshake = rail->ServerHandshake;
		p->orig_ServerHandshakeEx = rail->ServerHandshakeEx;
		rail->ServerHandshake = probe_rail_server_handshake;
		rail->ServerHandshakeEx = probe_rail_server_handshake_ex;
		rail->ServerExecuteResult = probe_rail_server_execute_result;
		rail->ServerSystemParam = probe_rail_server_system_param;
		rail->ServerLocalMoveSize = probe_rail_server_local_move_size;
		rail->ServerMinMaxInfo = probe_rail_server_min_max_info;
		rail->ServerZOrderSync = probe_rail_server_zorder_sync;
		rail->ServerGetAppIdResponse = probe_rail_server_get_appid_response;
	}
	else if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
	{
		/* Installs gdi_MapSurfaceToWindow/gdi_MapSurfaceToScaledWindow/gdi_ResetGraphics
		 * (and, unless --decode is given, since DeactivateClientDecoding is then TRUE, nulls
		 * SurfaceCommand/UpdateSurfaces). */
		freerdp_client_OnChannelConnectedEventHandler(&p->common, e);

		RdpgfxClientContext* gfx = (RdpgfxClientContext*)e->pInterface;
		p->orig_MapSurfaceToWindow = gfx->MapSurfaceToWindow;
		p->orig_MapSurfaceToScaledWindow = gfx->MapSurfaceToScaledWindow;
		p->orig_ResetGraphics = gfx->ResetGraphics;
		gfx->MapSurfaceToWindow = probe_gfx_map_surface_to_window;
		gfx->MapSurfaceToScaledWindow = probe_gfx_map_surface_to_scaled_window;
		gfx->ResetGraphics = probe_gfx_reset_graphics;

		/* P1: caps hooks. Timing is guaranteed by the DVC bring-up order: this handler
		 * runs from dvcman_create_channel's OnChannelConnected, and the advertise is only
		 * sent later, from dvcman_open_channel -> rdpgfx_on_open ->
		 * rdpgfx_send_supported_caps -- so the wrapper is always in place before the PDU
		 * exists. */
		p->orig_CapsAdvertise = gfx->CapsAdvertise;
		p->orig_CapsConfirm = gfx->CapsConfirm;
		gfx->CapsAdvertise = probe_gfx_caps_advertise;
		gfx->CapsConfirm = probe_gfx_caps_confirm;

		if (p->cfg.decode)
		{
			/* ADR-0017 §4 row A2 (adr/0005 §2): with --decode the full decode path must be
			 * installed; gdi_graphics_pipeline_init_ex nulls both callbacks when
			 * DeactivateClientDecoding is TRUE, and an upstream drift there would read as
			 * "zero SurfaceCommand stats, zero errors". Explicit check + connection abort
			 * rather than WINPR_ASSERT (an assert kills the process instead of ending the
			 * run, and is dropped by any NDEBUG build), same shape as the probe's
			 * AsyncUpdate refusal in post-connect. This handler cannot return a status, so
			 * it raises decodePathRefused for probe_main_loop to report (gate r1 B-1). */
			if (gfx->SurfaceCommand == NULL || gfx->UpdateSurfaces == NULL)
			{
				fprintf(stderr,
				        "rail-probe: --decode requested but the RDPGFX decode path is not installed "
				        "(SurfaceCommand %s, UpdateSurfaces %s) -- adr/0005 §2 invariant does not hold; "
				        "refusing the session (ADR-0017 §4 A2)\n",
				        gfx->SurfaceCommand ? "set" : "NULL", gfx->UpdateSurfaces ? "set" : "NULL");
				p->decodePathRefused = TRUE;
				freerdp_abort_connect_context(&p->common.context);
				return;
			}
			p->orig_SurfaceCommand = gfx->SurfaceCommand;
			gfx->SurfaceCommand = probe_gfx_surface_command;
		}
	}
	else
	{
		freerdp_client_OnChannelConnectedEventHandler(&p->common, e);
	}
}

static void probe_on_channel_disconnected(void* context, const ChannelDisconnectedEventArgs* e)
{
	probeContext* p = (probeContext*)context;
	log_event(p, "ChannelDisconnected", "\"name\":\"%s\"", e->name);

	if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0)
	{
		if (p->rail)
			p->rail->custom = NULL;
		p->rail = NULL;
	}
	else
	{
		freerdp_client_OnChannelDisconnectedEventHandler(&p->common, e);
	}
}

/* ------------------------------------------------------------------------------------ */
/* Certificate / logon callbacks                                                         */
/* ------------------------------------------------------------------------------------ */

static DWORD probe_verify_certificate_ex(freerdp* instance, const char* host, UINT16 port,
                                          const char* common_name, const char* subject,
                                          const char* issuer, const char* fingerprint,
                                          DWORD flags)
{
	probeContext* p = (probeContext*)instance->context;
	char hostEsc[256] = { 0 };
	char cnEsc[512] = { 0 };
	char subjEsc[512] = { 0 };
	char issEsc[512] = { 0 };
	char fpEsc[2048] = { 0 };
	json_escape(host, hostEsc, sizeof(hostEsc));
	json_escape(common_name, cnEsc, sizeof(cnEsc));
	json_escape(subject, subjEsc, sizeof(subjEsc));
	json_escape(issuer, issEsc, sizeof(issEsc));
	json_escape(fingerprint, fpEsc, sizeof(fpEsc));

	log_event(p, "VerifyCertificateEx",
	          "\"host\":\"%s\",\"port\":%u,\"commonName\":\"%s\",\"subject\":\"%s\","
	          "\"issuer\":\"%s\",\"fingerprint\":\"%s\",\"flags\":%lu",
	          hostEsc, (unsigned)port, cnEsc, subjEsc, issEsc, fpEsc, (unsigned long)flags);

	/* Accept unconditionally (probe, not a trust-decision tool) but only for this
	 * session -- never touches the on-disk known-hosts store. */
	return 2;
}

static int probe_logon_error_info(freerdp* instance, UINT32 data, UINT32 type)
{
	probeContext* p = (probeContext*)instance->context;
	const char* sd = freerdp_get_logon_error_info_data(data);
	const char* st = freerdp_get_logon_error_info_type(type);
	log_event(p, "LogonErrorInfo", "\"data\":\"%s\",\"type\":\"%s\"", sd ? sd : "", st ? st : "");
	return 1;
}

/* ------------------------------------------------------------------------------------ */
/* No-op GDI update callbacks (headless: we never blit anywhere)                         */
/* ------------------------------------------------------------------------------------ */

static BOOL probe_begin_paint(rdpContext* context)
{
	(void)context;
	return TRUE;
}

static BOOL probe_end_paint(rdpContext* context)
{
	(void)context;
	return TRUE;
}

static BOOL probe_play_sound(rdpContext* context, const PLAY_SOUND_UPDATE* play_sound)
{
	(void)context;
	(void)play_sound;
	return TRUE;
}

static BOOL probe_desktop_resize(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	rdpSettings* settings = context->settings;
	return gdi_resize(gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
	                   freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight));
}

static BOOL probe_keyboard_set_indicators(rdpContext* context, UINT16 led_flags)
{
	(void)context;
	(void)led_flags;
	return TRUE;
}

static BOOL probe_keyboard_set_ime_status(rdpContext* context, UINT16 imeId, UINT32 imeState,
                                           UINT32 imeConvMode)
{
	(void)context;
	(void)imeId;
	(void)imeState;
	(void)imeConvMode;
	return TRUE;
}

/* ------------------------------------------------------------------------------------ */
/* Connect lifecycle                                                                     */
/* ------------------------------------------------------------------------------------ */

/* ------------------------------------------------------------------------------------ */
/* The pre-connect settings PLAN (W3 lane F, ADR-0018 §2 lane F)                         */
/*                                                                                        */
/* One implementation, two consumers. probe_settings_plan enumerates, in order, every    */
/* setting this probe applies before connecting; probe_pre_connect feeds it the apply    */
/* sink (freerdp_settings_set_*), --print-plan feeds it the print sink. Because both     */
/* read the same list, the printed plan IS the connect path's settings sequence -- and   */
/* Scripts/test-rail-probe-plan.sh pins that sequence (no knobs: unchanged from before   */
/* the knobs existed; each knob: exactly its own two lines appended). A settings write   */
/* anywhere else in this file would make the plan a lie, which is why that script also   */
/* counts the freerdp_settings_set_ call sites. NLA note kept from the original block:   */
/* NLA allowed; TlsSecurity/RdpSecurity stay at their (also TRUE) defaults so the client */
/* still negotiates a fallback if the server can't do NLA.                                */
/* ------------------------------------------------------------------------------------ */

typedef enum
{
	PROBE_PLAN_BOOL,
	PROBE_PLAN_UINT32,
	PROBE_PLAN_STRING
} probePlanKind;

typedef struct
{
	const char* name;
	probePlanKind kind;
	size_t key;
	BOOL boolValue;
	UINT32 uint32Value;
	const char* stringValue;
} probePlanItem;

typedef BOOL (*probePlanSink)(void* ctx, const probePlanItem* item);

static BOOL probe_settings_plan(const probeConfig* cfg, probePlanSink sink, void* ctx)
{
#define PLAN_BOOL(KEY, VALUE)                                                        \
	do                                                                               \
	{                                                                                \
		probePlanItem item = { #KEY, PROBE_PLAN_BOOL, (size_t)(KEY), (VALUE), 0, NULL }; \
		if (!sink(ctx, &item))                                                       \
			return FALSE;                                                            \
	} while (0)
#define PLAN_UINT32(KEY, VALUE)                                                      \
	do                                                                               \
	{                                                                                \
		probePlanItem item = { #KEY, PROBE_PLAN_UINT32, (size_t)(KEY), FALSE, (VALUE), NULL }; \
		if (!sink(ctx, &item))                                                       \
			return FALSE;                                                            \
	} while (0)
#define PLAN_STRING(KEY, VALUE)                                                      \
	do                                                                               \
	{                                                                                \
		probePlanItem item = { #KEY, PROBE_PLAN_STRING, (size_t)(KEY), FALSE, 0, (VALUE) }; \
		if (!sink(ctx, &item))                                                       \
			return FALSE;                                                            \
	} while (0)

	PLAN_BOOL(FreeRDP_CertificateCallbackPreferPEM, TRUE);
	PLAN_UINT32(FreeRDP_OsMajorType, OSMAJORTYPE_UNIX);
	PLAN_UINT32(FreeRDP_OsMinorType, OSMINORTYPE_NATIVE_XSERVER);
	PLAN_BOOL(FreeRDP_RemoteApplicationMode, TRUE);
	PLAN_STRING(FreeRDP_RemoteApplicationProgram, cfg->app);
	PLAN_BOOL(FreeRDP_SupportGraphicsPipeline, TRUE);
	PLAN_BOOL(FreeRDP_HiDefRemoteApp, cfg->no_hidef ? FALSE : TRUE);
	PLAN_BOOL(FreeRDP_NlaSecurity, TRUE);
	/* The knobs, appended after today's sequence so that without them the plan is byte-identical
	 * to what this probe has always applied. Both fields of a pair are written together. */
	if (cfg->desktop_w > 0 && cfg->desktop_h > 0)
	{
		PLAN_UINT32(FreeRDP_DesktopWidth, cfg->desktop_w);
		PLAN_UINT32(FreeRDP_DesktopHeight, cfg->desktop_h);
	}
	if (cfg->scale_desktop > 0 && cfg->scale_device > 0)
	{
		PLAN_UINT32(FreeRDP_DesktopScaleFactor, cfg->scale_desktop);
		PLAN_UINT32(FreeRDP_DeviceScaleFactor, cfg->scale_device);
	}
#undef PLAN_BOOL
#undef PLAN_UINT32
#undef PLAN_STRING
	return TRUE;
}

/* The apply sink: the only three freerdp_settings_set_* calls the plan ever turns into. */
static BOOL probe_plan_apply(void* ctx, const probePlanItem* item)
{
	rdpSettings* settings = (rdpSettings*)ctx;
	switch (item->kind)
	{
		case PROBE_PLAN_BOOL:
			return freerdp_settings_set_bool(settings, (FreeRDP_Settings_Keys_Bool)item->key,
			                                 item->boolValue);
		case PROBE_PLAN_UINT32:
			return freerdp_settings_set_uint32(settings, (FreeRDP_Settings_Keys_UInt32)item->key,
			                                   item->uint32Value);
		case PROBE_PLAN_STRING:
			return freerdp_settings_set_string(settings, (FreeRDP_Settings_Keys_String)item->key,
			                                   item->stringValue);
		default:
			return FALSE;
	}
}

/* The print sink (--print-plan): one line per setting, in plan order. */
static BOOL probe_plan_print(void* ctx, const probePlanItem* item)
{
	FILE* out = (FILE*)ctx;
	switch (item->kind)
	{
		case PROBE_PLAN_BOOL:
			return fprintf(out, "set %s = %s\n", item->name, item->boolValue ? "TRUE" : "FALSE") > 0;
		case PROBE_PLAN_UINT32:
			return fprintf(out, "set %s = %u\n", item->name, (unsigned)item->uint32Value) > 0;
		case PROBE_PLAN_STRING:
			return fprintf(out, "set %s = \"%s\"\n", item->name, item->stringValue ? item->stringValue : "") > 0;
		default:
			return FALSE;
	}
}

static BOOL probe_pre_connect(freerdp* instance)
{
	probeContext* p = (probeContext*)instance->context;
	rdpSettings* settings = instance->context->settings;

	log_event(p, "PreConnect", NULL);

	/* Every pre-connect setting comes from the plan above -- see its header comment. */
	if (!probe_settings_plan(&p->cfg, probe_plan_apply, settings))
		return FALSE;

	if (PubSub_SubscribeChannelConnected(instance->context->pubSub, probe_on_channel_connected) <
	    0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub,
	                                        probe_on_channel_disconnected) < 0)
		return FALSE;

	return TRUE;
}

static BOOL probe_post_connect(freerdp* instance)
{
	probeContext* p = (probeContext*)instance->context;
	log_event(p, "PostConnect", NULL);

	/* Upgrade-gate assertion (W2 item 2, adr/0005 §7): the whole two-lane threading
	 * model -- and the tid-separation regression assertion the replay gate now carries --
	 * presumes the AsyncUpdate proxy thread structurally does not exist (3.30.0 forces it
	 * off via update.c's FORCE_ASYNC_UPDATE_OFF; its shallow-copy UAF is unreachable only
	 * because of that). An upstream that re-enables it, or a stray config that sets the
	 * deprecated flag, must fail the run loudly, not deliver events from a thread the
	 * model never measured. Returning FALSE here does better than refusing after the
	 * fact: freerdp.c short-circuits on a failed PostConnect BEFORE calling
	 * update_post_connect -- the one place the async proxy is ever created -- so the
	 * proxy thread never comes into existence at all. Explicit check, not WINPR_ASSERT:
	 * this tool builds
	 * RelWithDebInfo, where NDEBUG compiles asserts out -- a gate assertion that
	 * disappears in the gate's own build would be decoration. */
	if (freerdp_settings_get_bool(instance->context->settings, FreeRDP_AsyncUpdate))
	{
		fprintf(stderr, "rail-probe: FreeRDP_AsyncUpdate is TRUE -- the adr/0005 two-lane "
		                "threading model does not hold; refusing to record\n");
		return FALSE;
	}

	if (!gdi_init(instance, PIXEL_FORMAT_XRGB32))
		return FALSE;

	rdpContext* context = instance->context;

	/* Headless by default: don't decode/blit anything. gdi_graphics_pipeline_init_ex() still
	 * wires MapSurfaceToWindow/MapSurfaceToScaledWindow/ResetGraphics unconditionally -- only
	 * SurfaceCommand/UpdateSurfaces/UpdateSurfaceArea get nulled -- so our GFX wrappers above
	 * still see real traffic either way. --decode leaves this at its library default (FALSE)
	 * so the real gdi_SurfaceCommand runs and our per-codecId wrapper sees actual frames. */
	if (!p->cfg.decode)
	{
		if (!freerdp_settings_set_bool(context->settings, FreeRDP_DeactivateClientDecoding, TRUE))
			return FALSE;
	}

	context->update->BeginPaint = probe_begin_paint;
	context->update->EndPaint = probe_end_paint;
	context->update->PlaySound = probe_play_sound;
	context->update->DesktopResize = probe_desktop_resize;
	context->update->SetKeyboardIndicators = probe_keyboard_set_indicators;
	context->update->SetKeyboardImeStatus = probe_keyboard_set_ime_status;
	return TRUE;
}

static void probe_post_disconnect(freerdp* instance)
{
	probeContext* p = (probeContext*)instance->context;
	log_event(p, "PostDisconnect", NULL);

	PubSub_UnsubscribeChannelConnected(instance->context->pubSub, probe_on_channel_connected);
	PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub,
	                                      probe_on_channel_disconnected);
	gdi_free(instance);
}

static void probe_post_final_disconnect(freerdp* instance)
{
	probeContext* p = (probeContext*)instance->context;
	log_event(p, "PostFinalDisconnect", NULL);
}

/* ------------------------------------------------------------------------------------ */
/* RDP_CLIENT_ENTRY_POINTS callbacks                                                     */
/* ------------------------------------------------------------------------------------ */

static BOOL probe_client_new(freerdp* instance, rdpContext* context)
{
	if (!instance || !context)
		return FALSE;

	instance->PreConnect = probe_pre_connect;
	instance->PostConnect = probe_post_connect;
	instance->PostDisconnect = probe_post_disconnect;
	instance->PostFinalDisconnect = probe_post_final_disconnect;
	instance->LogonErrorInfo = probe_logon_error_info;
	instance->VerifyCertificateEx = probe_verify_certificate_ex;
	return TRUE;
}

static void probe_client_free(freerdp* instance, rdpContext* context)
{
	(void)instance;
	(void)context;
}

static int probe_client_start(rdpContext* context)
{
	(void)context;
	return 0;
}

static int probe_client_stop(rdpContext* context)
{
	(void)context;
	return 0;
}

static BOOL probe_global_init(void)
{
	return freerdp_handle_signals() == 0;
}

static void probe_global_uninit(void)
{
}

/* ------------------------------------------------------------------------------------ */
/* Main loop                                                                             */
/* ------------------------------------------------------------------------------------ */

static UINT probe_run_second_exec(probeContext* p)
{
	char progEsc[512] = { 0 };
	json_escape(p->cfg.second_exec, progEsc, sizeof(progEsc));

	log_event(p, "SecondExecBegin", "\"program\":\"%s\"", progEsc);

	RAIL_EXEC_ORDER exec = { 0 };
	exec.RemoteApplicationProgram = p->cfg.second_exec;

	UINT rc = p->rail->ClientExecute(p->rail, &exec);

	log_event(p, "SecondExecEnd", "\"program\":\"%s\",\"rc\":%u", progEsc, (unsigned)rc);
	return rc;
}

/* Mirrors client/Sample/tf_freerdp.c's tf_client_thread_proc(), plus a bounded wait so we
 * can poll for the --second-exec delay and this leg's deadline (p->leg_seconds: --duration,
 * or leg 1's seconds under --reconnect-leg) from this same thread without spinning up a
 * timer thread. The deadline travels in the context rather than as a parameter so that this
 * signature stays the anchor GfxDecodePathInvariantTests reads the function by. */
static DWORD probe_main_loop(freerdp* instance, probeContext* p)
{
	DWORD result = 0;

	BOOL rc = freerdp_connect(instance);
	if (!rc)
	{
		result = freerdp_get_last_error(instance->context);
		log_event(p, "ConnectFailed", "\"error\":%u,\"errorString\":\"%s\"", result,
		          freerdp_get_last_error_string(result));
		goto disconnect;
	}

	log_event(p, "ConnectSucceeded", NULL);
	p->connect_ms = get_mono_ms(p);

	while (!freerdp_shall_disconnect_context(instance->context))
	{
		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
		DWORD nCount = freerdp_get_event_handles(instance->context, handles, ARRAYSIZE(handles));
		if (nCount == 0)
		{
			log_event(p, "EventHandlesFailed", NULL);
			break;
		}

		DWORD status = WaitForMultipleObjects(nCount, handles, FALSE, 200);
		if (status == WAIT_FAILED)
		{
			log_event(p, "WaitFailed", NULL);
			break;
		}

		if (status != WAIT_TIMEOUT)
		{
			if (!freerdp_check_event_handles(instance->context))
			{
				if (freerdp_get_last_error(instance->context) == FREERDP_ERROR_SUCCESS)
					log_event(p, "CheckEventHandlesFailed", NULL);
				break;
			}
		}

		uint64_t now = get_mono_ms(p);
		uint64_t sinceConnect = now - p->connect_ms;

		if (p->cfg.second_exec[0] != '\0' && !p->second_exec_sent && p->rail &&
		    sinceConnect >= (uint64_t)p->cfg.second_delay * 1000)
		{
			probe_run_second_exec(p);
			p->second_exec_sent = true;
		}

		if (sinceConnect >= (uint64_t)p->leg_seconds * 1000)
		{
			log_event(p, "DurationElapsed", "\"sinceConnectMs\":%llu",
			          (unsigned long long)sinceConnect);
			p->leg_timer_elapsed = true;
			break;
		}
	}

disconnect:
	freerdp_disconnect(instance);
	/* ADR-0017 §4 A2 (gate r1 B-1): the refusal above exits the loop with a clean last error;
	 * make it visible in the JSONL and in the exit code (main returns this result), so a run
	 * whose decode path was missing can never read as a successful capture. */
	if (p->decodePathRefused)
	{
		log_event(p, "DecodePathRefused", "\"reason\":\"RDPGFX decode path not installed (adr/0005 section 2, ADR-0017 section 4 A2)\"");
		if (result == 0)
			result = 1;
	}
	return result;
}

/* R-6 lane G: a stop request during a --reconnect-leg run. FreeRDP's term handler (SIGINT,
 * SIGTERM, ...) does not end the process: it runs the registered cleanup handlers -- the connect
 * path registers one per live connection, which aborts it -- and returns. Between the legs there
 * is no connection and so no abort handler; without this one an operator's Ctrl-C in the gap
 * would only cut the sleep short, and leg 2 would dial anyway. main registers it once for a
 * two-leg run (before leg 1 connects, so it sits first in upstream's handler table) and removes
 * it after the last leg; it only raises a sig_atomic_t flag, which is async-signal-safe, and
 * main reads that flag during the gap and before leg 2. */
static void probe_leg_stop_signal(int signum, const char* signame, void* context)
{
	(void)signum;
	(void)signame;
	((probeRun*)context)->stop_requested = 1;
}

/* ------------------------------------------------------------------------------------ */
/* Summary                                                                               */
/* ------------------------------------------------------------------------------------ */

static void print_summary(const probeRun* run, const probeConfig* cfg)
{
	printf("{");
	printf("\"hidef\":%s,", cfg->no_hidef ? "false" : "true");

	printf("\"eventCounts\":{");
	for (size_t i = 0; i < run->event_counts_count; i++)
		printf("%s\"%s\":%llu", i ? "," : "", run->event_counts[i].name,
		       (unsigned long long)run->event_counts[i].count);
	printf("},");

	printf("\"windowsCreated\":[");
	for (size_t i = 0; i < run->created_count; i++)
		printf("%s%u", i ? "," : "", run->created_ids[i]);
	printf("],");

	printf("\"windowsDeleted\":[");
	for (size_t i = 0; i < run->deleted_count; i++)
		printf("%s%u", i ? "," : "", run->deleted_ids[i]);
	printf("],");

	printf("\"execResults\":[");
	for (size_t i = 0; i < run->exec_results_count; i++)
	{
		printf("%s{\"program\":\"%s\",\"execResult\":%u,\"rawResult\":%u}", i ? "," : "",
		       run->exec_results[i].program ? run->exec_results[i].program : "",
		       run->exec_results[i].execResult, run->exec_results[i].rawResult);
	}
	printf("],");

	printf("\"decode\":%s,", cfg->decode ? "true" : "false");
	printf("\"codecCounts\":[");
	for (size_t i = 0; i < run->codec_counts_count; i++)
	{
		printf("%s{\"codecId\":%u,\"name\":\"%s\",\"count\":%llu}", i ? "," : "",
		       run->codec_counts[i].codecId, codec_id_name(run->codec_counts[i].codecId),
		       (unsigned long long)run->codec_counts[i].count);
	}
	printf("]");

	printf("}\n");
	fflush(stdout);
}

/* ------------------------------------------------------------------------------------ */
/* Launcher handshake (direct-invocation guardrail)                                      */
/*                                                                                       */
/* This binary dials a live machine, and the live-host boundary rule -- only ever the    */
/* owner's own PC on the owner's own LAN -- is enforced by crdp_assert_lab_boundary in   */
/* Scripts/lib.sh, which Scripts/probe.sh calls before it builds or runs anything. But a */
/* built rail-probe sitting in Tools/rail-probe/build/ can be run straight from a shell, */
/* and that path never passes the gate.                                                  */
/*                                                                                       */
/* THREAT MODEL: accidental ungated use, exactly like the rest of the boundary           */
/* mechanism. This is a guardrail against a mistake -- a stale command recalled from     */
/* shell history, a copy-pasted invocation, a script that learned the binary's path --    */
/* NOT a defence against a malicious local user, who owns the process environment and    */
/* can set anything they like. A defence against that is not achievable here and is not  */
/* attempted.                                                                            */
/*                                                                                       */
/* So the check is a handshake, not a third implementation of the boundary rule. The     */
/* rule has exactly one implementation (the shell gate); re-deriving "is this address    */
/* inside the allowed segments" in C would mean two more things that must agree with it  */
/* forever -- a CIDR comparison and a reader of the untracked boundary file -- and would */
/* put a copy of that logic in a public source file. Instead this asks a single question: */
/* "did the launcher that already ran the gate start me?"                                */
/*                                                                                       */
/* Contract, and it has to match Scripts/probe.sh (the export there is the other half):  */
/*   MACDOWS_BOUNDARY_GATED=1                 -- set by Scripts/probe.sh, and only after  */
/*                                              crdp_assert_lab_boundary has passed.      */
/*   MACDOWS_BOUNDARY_GATED=skip-gate-i-know  -- deliberate manual override (below).      */
/*   anything else, including unset or empty  -- refuse, exit 78.                         */
/*                                                                                       */
/* The OVERRIDE is spelled as a sentence rather than "1" on purpose -- not because that     */
/* makes it hard to discover (it does not; this whole file is public, and "1" is a          */
/* perfectly good token for the launcher, which is a program and cannot mistype it). The    */
/* point is narrower: an override that a human types has to be one nobody sets reflexively  */
/* or inherits from an unrelated convention, and "1" is exactly the value that arrives by   */
/* accident. "skip-gate-i-know" also carries its own condition -- you must already have     */
/* established, by other means, that the target is inside the owner's lab boundary -- and   */
/* it is greppable, so an override that escapes into a script or a CI file is findable.     */
/* None of this makes the handshake a lock; see the threat model above.                     */
/*                                                                                       */
/* Exit 78 is the family's refusal code: Scripts/run-window-smoke.command exits 78 on a   */
/* gate refusal too, so a caller can tell "refused by the boundary contract" apart from   */
/* an ordinary probe failure without parsing text.                                        */
/*                                                                                       */
/* The refusal never prints a host, a credential or a segment -- there is nothing to      */
/* print, since this runs before any argument or environment value is read.               */
/* ------------------------------------------------------------------------------------ */

static bool probe_boundary_handshake_ok(void)
{
	const char* gated = getenv("MACDOWS_BOUNDARY_GATED");

	if (!gated)
		return false;
	if (strcmp(gated, "1") == 0)
		return true; /* exported by Scripts/probe.sh once the boundary gate has passed */
	if (strcmp(gated, "skip-gate-i-know") == 0)
		return true; /* deliberate manual override -- see the comment block above */
	return false;
}

/* ------------------------------------------------------------------------------------ */
/* main                                                                                  */
/* ------------------------------------------------------------------------------------ */

int main(int argc, char** argv)
{
	/* First statement in main(), deliberately: ahead of parse_args (which reads
	 * WIN_HOST/WIN_USER/WIN_PASS out of the environment) and ahead of every FreeRDP call,
	 * so an ungated run touches no credential, allocates no client context and opens no
	 * file, and --help is refused too. Nothing here depends on argc/argv, so there is no
	 * argument shape that can reach past it. (It is not the first code in the *process* --
	 * the dynamic linker runs libfreerdp3/winpr3/ffmpeg initialisers before main by
	 * construction. This translation unit adds no constructor of its own, so nothing of
	 * ours runs earlier, and Scripts/test-lab-boundary.sh pins that no statement is ever
	 * inserted between main's brace and this line.) */
	if (!probe_boundary_handshake_ok())
	{
		fprintf(stderr,
		        /* Hand-wrapped to fit 80 columns: this is the last thing a confused
		         * operator reads, and a ragged wrap is where they stop reading. */
		        "rail-probe: refusing to run -- started directly, without the launcher "
		        "handshake.\n"
		        "This tool dials a live host. Run it through Scripts/probe.sh, which\n"
		        "verifies the live-host boundary first and only then hands this process\n"
		        "MACDOWS_BOUNDARY_GATED.\n"
		        "If you have already verified the boundary by other means, the deliberate\n"
		        "override is documented at MACDOWS_BOUNDARY_GATED in\n"
		        "Tools/rail-probe/rail-probe.c.\n");
		return 78;
	}

	probeConfig cfg;
	if (!parse_args(argc, argv, &cfg))
		return 2;
	/* --print-plan (W3 lane F): describe, never dial. Sits after the handshake guard on purpose
	 * -- the guard is main's first act and stays so -- and before freerdp_client_context_new, so
	 * no FreeRDP context, file or socket is ever created on this path. */
	if (cfg.print_plan)
	{
		if (!probe_settings_plan(&cfg, probe_plan_print, stdout))
			return 1;
		/* R-6 lane G: a --reconnect-leg run prints exactly one more line, after every set line
		 * and not starting with "set ", so any reader that counts setting lines is unaffected.
		 * There is no second set block: each leg's PreConnect applies this very plan to its own
		 * fresh context, so the lines above are the truth for both legs. Without the knob
		 * nothing is added -- the output is byte-identical to before.
		 *
		 * With --second-exec as well, the same line ends in second-exec=leg1-only: an archived
		 * rail-plan must be the truth for both legs, and leg 2 never sends the second launch (see
		 * the leg loop). Without --second-exec the line is byte-identical to before. */
		if (cfg.leg1_seconds > 0)
		{
			if (fprintf(stdout, "reconnect-leg leg1-seconds=%u gap-seconds=%u leg2-seconds=%d context=new settings=same",
			            (unsigned)cfg.leg1_seconds, (unsigned)cfg.gap_seconds, cfg.duration) <= 0)
				return 1;
			if (cfg.second_exec[0] != '\0' && fprintf(stdout, " second-exec=leg1-only") <= 0)
				return 1;
			if (fprintf(stdout, "\n") <= 0)
				return 1;
		}
		return 0;
	}

	RDP_CLIENT_ENTRY_POINTS entryPoints = { 0 };
	entryPoints.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	entryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
	entryPoints.GlobalInit = probe_global_init;
	entryPoints.GlobalUninit = probe_global_uninit;
	entryPoints.ContextSize = sizeof(probeContext);
	entryPoints.ClientNew = probe_client_new;
	entryPoints.ClientFree = probe_client_free;
	entryPoints.ClientStart = probe_client_start;
	entryPoints.ClientStop = probe_client_stop;

	/* R-6 lane G (adr/0019 §2 row G): the leg loop. Without --reconnect-leg it runs once, and
	 * every call in it happens in the order it always has -- context, cfg, lock, t0, --out,
	 * credentials, start, main loop to --duration, stop -- with one move: the context is now
	 * freed before the summary is printed instead of after it, which nothing can observe (see
	 * the note at the free). With the knob a second
	 * pass runs the SAME text on a NEW client context -- the reconnect adr/0005 §4 defines (full
	 * teardown, then a fresh context; the product creates one per -start as well), never the
	 * old context reused. So nothing a server wrote into leg 1's settings (an auto-reconnect
	 * cookie, a server-chosen desktop size) can reach leg 2, and --print-plan stays the truth
	 * for both legs. Each call exists once in this file and sits here, in main below the
	 * handshake guard, not in a helper above main: Scripts/test-lab-boundary.sh pins that the
	 * first context creation in the file comes after the guard, and
	 * Scripts/test-rail-probe-plan.sh pins the one-copy shapes.
	 *
	 * Leg 2 starts only after a leg 1 that ended on its own timer (it wrote DurationElapsed)
	 * with a clean result and no stop request. Every other ending -- ConnectFailed, a failed
	 * wait or event check, DecodePathRefused, a signal -- ends the run with today's exit-code
	 * meaning. The gap passes with no client context alive. Both legs append to one --out file
	 * on one clock; a leg starts at its PreConnect line, so the second PreConnect is the leg
	 * boundary, and the summary counts both legs together (eventCounts.PreConnect == 2).
	 *
	 * `run` is static so that its address, which the stop handler holds, outlives main's frame
	 * on every exit path, including the early returns below. */
	static probeRun run;
	FILE* out = NULL;
	const int legs = (cfg.leg1_seconds > 0) ? 2 : 1;
	int rc = 0;
	for (int leg = 1; leg <= legs; leg++)
	{
		rdpContext* context = freerdp_client_context_new(&entryPoints);
		if (!context)
		{
			fprintf(stderr, "freerdp_client_context_new failed\n");
			return 1;
		}

		probeContext* p = (probeContext*)context;
		g_probe = p;
		p->cfg = cfg;
		p->run = &run;
		if (leg == 1)
		{
			/* Once per run, never per leg (see probeRun). */
			pthread_mutex_init(&run.log_lock, NULL);
			clock_gettime(CLOCK_MONOTONIC, &run.t0);

			if (legs > 1 && !freerdp_add_signal_cleanup_handler(&run, probe_leg_stop_signal))
			{
				fprintf(stderr, "failed to register the --reconnect-leg stop handler\n");
				freerdp_client_context_free(context);
				return 1;
			}

			out = fopen(cfg.out_path, "w");
			if (!out)
			{
				fprintf(stderr, "failed to open --out file '%s': %s\n", cfg.out_path,
				        strerror(errno));
				freerdp_client_context_free(context);
				return 1;
			}
		}
		p->out = out;
		p->leg_seconds = (leg < legs) ? (int)cfg.leg1_seconds : cfg.duration;
		/* ADR-0021 L-B: --second-exec launches in leg 1 only. Leg 2 starts with the flag already
		 * set, so the one send condition in probe_main_loop excludes it and no new launch is
		 * mixed into the window list leg 2 exists to read. A one-leg run starts false, as the
		 * zeroed fresh context always did. */
		p->second_exec_sent = (leg != 1);

		rdpSettings* settings = context->settings;
		if (!freerdp_settings_set_string(settings, FreeRDP_ServerHostname, p->cfg.host) ||
		    !freerdp_settings_set_string(settings, FreeRDP_Username, p->cfg.user) ||
		    !freerdp_settings_set_string(settings, FreeRDP_Password, p->cfg.pass))
		{
			fprintf(stderr, "failed to apply host/user/pass settings\n");
			fclose(out);
			freerdp_client_context_free(context);
			return 1;
		}

		if (freerdp_client_start(context) != 0)
		{
			fprintf(stderr, "freerdp_client_start failed\n");
			rc = 1;
		}
		else
		{
			DWORD res = probe_main_loop(context->instance, p);
			rc = (int)res;
			if (freerdp_client_stop(context) != 0)
				rc = 1;
		}
		const bool timer_elapsed = p->leg_timer_elapsed;

		/* Nothing of ours runs inside the free: the disconnect at the end of probe_main_loop
		 * already ran PostDisconnect (channel events unsubscribed) and closed the channels, so
		 * no event can be logged from here on, and the summary below reads only run. */
		freerdp_client_context_free(context);
		g_probe = NULL;

		if (leg < legs)
		{
			if (timer_elapsed && rc == 0)
			{
				/* One-second steps, so a stop request is honoured within a second even if the
				 * signal was delivered to a thread other than this one. */
				for (uint32_t s = 0; s < cfg.gap_seconds && !run.stop_requested; s++)
					(void)sleep(1);
			}
			if (!timer_elapsed || rc != 0 || run.stop_requested)
			{
				fprintf(stderr, "rail-probe: leg 2 not started -- leg 1 did not end on its own "
				                "timer with a clean result, or a stop signal arrived\n");
				break;
			}
		}
	}
	if (legs > 1)
		(void)freerdp_del_signal_cleanup_handler(&run, probe_leg_stop_signal);

	print_summary(&run, &cfg);

	if (out)
		fclose(out);
	pthread_mutex_destroy(&run.log_lock);
	free(run.created_ids);
	free(run.deleted_ids);
	for (size_t i = 0; i < run.exec_results_count; i++)
		free(run.exec_results[i].program);
	free(run.exec_results);
	free(run.event_counts);
	free(run.codec_counts);
	return rc;
}
