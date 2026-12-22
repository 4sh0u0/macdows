/**
 * rdpsnd-check: an offline check of what the built-in rdpsnd channel of the FreeRDP prefix it is
 * linked with does under the argument vector the App's On mode passes (App/CRBridge/CRSession.mm,
 * crb_rdpsnd_playback_args; adr/0026 L1, the risks A-8 / A-9 and L1 gate r1 m-8). No socket, no
 * host, no credentials, and NO SOUND: the channel is loaded from the prefix through fake
 * channel-manager entry points (the same kind of entry cliprdr-check uses), its playback thread is
 * the real one the channel creates for itself, and the server's PDUs are fed in at the channel's
 * open-event entry point.
 *
 * Where the server's bytes come from: every server PDU is produced by FreeRDP's OWN server-side
 * rdpsnd encoder -- channels/rdpsnd/server/rdpsnd_main.c and channels/rdpsnd/common/
 * rdpsnd_common.c of the vendored source, compiled into this binary unchanged
 * (Tools/rdpsnd-check/CMakeLists.txt). Its writes go through WinPR's WTS API, which this check
 * routes to a capture with WTSRegisterWtsApiFunctionTable. What the client sends is captured at the
 * channel's write entry point (pVirtualChannelWriteEx), so the channel's own serializers run.
 *
 * Why it is silent: the `mac` backend is the prefix's own (sys:mac resolves to it through the addin
 * provider), and its FormatSupported is the real one, but this check installs an addin provider in
 * front of FreeRDP's that wraps the backend's registration and replaces Open, Play, SetVolume and
 * Close with recorders before the channel ever holds the device. No wave PDU is fed unless the
 * device the channel registered carries the recorders (the safety gate; self-check 3 shows the gate
 * refuses an unwrapped device). The AVFoundation cases (rdpsnd-av-probe.m) run in a child process
 * and never start an engine on a device: one never starts at all, the other renders offline.
 *
 * The AVFoundation probes run with an upper bound (PROBE_SECONDS, then killed). A probe is a skip in
 * exactly one shape -- no default output device, exit 3 and the probe's own "<mode>.exception=1"
 * line; without a device the graph probe is not started at all -- and every other failure is a
 * FAIL. RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE=1 is a TEST-ONLY switch that makes this process judge as
 * if CoreAudio reported no default output device (the system's settings are not touched); the
 * verdict line then says it is not a real result. Self-checks 5-8 take the no-device, crash,
 * near-miss and hang paths for real (children in the selftest-* modes, which call no AVFoundation).
 * Not run in CI (adr/0026 A-8): Scripts/test-rdpsnd.sh runs it on the maintainer's Mac.
 *
 * Usage: rdpsnd-check <freerdp-prefix> <arg0> <arg1> ...   the App's argument vector, arg0 being
 *        the token RDPSND_CHANNEL_NAME (Scripts/test-rdpsnd.sh reads the vector from CRSession.mm)
 *        rdpsnd-check --av-probe graph|manual|selftest-*      (internal: the child process)
 * Exit:  0 PASS; 1 FAIL (the channel does not behave as recorded below); 2 ERROR (could not judge,
 *        including a failed CoreAudio device query).
 *        With RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE=1 a PASS still exits 0; Scripts/test-rdpsnd.sh, not
 *        this tool, turns such a PASS into its exit 3. --av-probe (the child) has its own codes.
 */

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <CoreAudio/CoreAudio.h>

#include <winpr/crt.h>
#include <winpr/stream.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>
#include <winpr/wtsapi.h>
#include <freerdp/addin.h>
#include <freerdp/channels/rdpsnd.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/rdpsnd.h>
#include <freerdp/codec/audio.h>
#include <freerdp/codec/dsp.h>
#include <freerdp/freerdp.h>
#include <freerdp/server/rdpsnd.h>
#include <freerdp/settings.h>
#include <freerdp/svc.h>

#include "rdpsnd_common.h" /* CHANNEL_VERSION_WIN_8 (vendored common header) */

extern char** environ;
int rdpsnd_av_probe_main(const char* mode);

#define CHECK_PASS 0
#define CHECK_FAIL 1
#define CHECK_ERROR 2

#define EXPECTED_CASES 14u
#define EXPECTED_SELF_CHECKS 8u
#define PROBE_SECONDS 60
#define TEST_SWITCH "RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE"
#define MAX_PDUS 4096
#define BODY_MAX 1024
#define MAX_ARGS 16
#define BARRIER_SECONDS 5
#define STALL_SECONDS 2
#define PLAY_MAX 65536
#define Q4_WAVES 256u
#define Q4_WAVE_BYTES 16000u

/* ==================================================================================== *
 * Bookkeeping: case lines, why-texts, skips.
 * ==================================================================================== */

static char g_why[1024];
static size_t g_casesRun = 0;
static size_t g_casesFailed = 0;
static size_t g_casesSkipped = 0;
static size_t g_harnessErrors = 0;
static BOOL g_harnessFault = FALSE;
static const char* g_skipReason = NULL;

static void why(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
static void why(const char* fmt, ...)
{
	const size_t used = strlen(g_why);
	if (used + 4 >= sizeof(g_why))
		return;
	if (used)
		(void)snprintf(g_why + used, sizeof(g_why) - used, "; ");
	va_list ap;
	va_start(ap, fmt);
	(void)vsnprintf(g_why + strlen(g_why), sizeof(g_why) - strlen(g_why), fmt, ap);
	va_end(ap);
}

static void harness(BOOL ok, const char* what)
{
	if (!ok)
	{
		g_harnessFault = TRUE;
		why("harness: %s", what);
	}
}

static void finish(size_t n, const char* name)
{
	g_casesRun++;
	const char* word = "ok";
	if (g_harnessFault)
	{
		word = "ERROR: ";
		g_harnessErrors++;
	}
	else if (g_why[0] != '\0')
	{
		word = "FAIL: ";
		g_casesFailed++;
	}
	else if (g_skipReason)
	{
		word = "skip: ";
		g_casesSkipped++;
	}
	(void)printf("case %02zu: %-62s -> %s%s\n", n, name, word,
	             g_why[0] ? g_why : (g_skipReason ? g_skipReason : ""));
	(void)fflush(stdout);
	g_harnessFault = FALSE;
	g_skipReason = NULL;
	g_why[0] = '\0';
}

/* ==================================================================================== *
 * The client side's writes (what the channel sends to the "server").
 * ==================================================================================== */

typedef struct
{
	BYTE msgType;
	UINT16 bodySize;
	size_t length;
	size_t keptLen;
	BYTE bytes[BODY_MAX];
} ClientPdu;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static ClientPdu g_pdus[MAX_PDUS];
static size_t g_pduCount = 0; /* counts beyond MAX_PDUS too */

typedef struct
{
	void* userParam;
	PCHANNEL_INIT_EVENT_EX_FN initEvent;
	PCHANNEL_OPEN_EVENT_EX_FN openEvent;
	DWORD openHandle;
	BOOL live;
	BOOL connected;
	char initHandle; /* its address is the init handle */
} Instance;

static Instance g_inst;
static rdpContext* g_context = NULL;

static UINT VCAPITYPE fake_init_ex(LPVOID userParam, WINPR_ATTR_UNUSED LPVOID clientContext,
                                   WINPR_ATTR_UNUSED LPVOID initHandle, WINPR_ATTR_UNUSED PCHANNEL_DEF channel,
                                   WINPR_ATTR_UNUSED INT channelCount, WINPR_ATTR_UNUSED ULONG version,
                                   PCHANNEL_INIT_EVENT_EX_FN initEvent)
{
	g_inst.userParam = userParam;
	g_inst.initEvent = initEvent;
	return CHANNEL_RC_OK;
}

static UINT VCAPITYPE fake_open_ex(WINPR_ATTR_UNUSED LPVOID initHandle, LPDWORD openHandle,
                                   WINPR_ATTR_UNUSED PCHAR name, PCHANNEL_OPEN_EVENT_EX_FN openEvent)
{
	*openHandle = 0x52;
	g_inst.openHandle = 0x52;
	g_inst.openEvent = openEvent;
	return CHANNEL_RC_OK;
}

static UINT VCAPITYPE fake_close_ex(WINPR_ATTR_UNUSED LPVOID initHandle, WINPR_ATTR_UNUSED DWORD openHandle)
{
	return CHANNEL_RC_OK;
}

/* The channel manager's write: records the PDU and frees the stream at once (a real manager frees
 * it on WRITE_COMPLETE). Runs on whichever thread the channel writes from (its playback thread for
 * everything after the format exchange). */
static UINT VCAPITYPE fake_write_ex(WINPR_ATTR_UNUSED LPVOID initHandle, WINPR_ATTR_UNUSED DWORD openHandle,
                                    LPVOID data, ULONG length, LPVOID userData)
{
	const BYTE* bytes = (const BYTE*)data;
	pthread_mutex_lock(&g_lock);
	const size_t index = g_pduCount++;
	if (index < MAX_PDUS)
	{
		ClientPdu* pdu = &g_pdus[index];
		memset(pdu, 0, sizeof(*pdu));
		pdu->length = length;
		if (bytes && length >= 4)
		{
			pdu->msgType = bytes[0];
			pdu->bodySize = (UINT16)(bytes[2] | (bytes[3] << 8));
		}
		pdu->keptLen = length < BODY_MAX ? length : BODY_MAX;
		if (bytes)
			memcpy(pdu->bytes, bytes, pdu->keptLen);
	}
	pthread_cond_broadcast(&g_cond);
	pthread_mutex_unlock(&g_lock);
	if (userData)
		Stream_Free((wStream*)userData, TRUE);
	return CHANNEL_RC_OK;
}

static size_t pdu_mark(void)
{
	pthread_mutex_lock(&g_lock);
	const size_t n = g_pduCount;
	pthread_mutex_unlock(&g_lock);
	return n;
}

static size_t count_type_since(size_t from, BYTE type)
{
	size_t n = 0;
	pthread_mutex_lock(&g_lock);
	for (size_t i = from; i < g_pduCount && i < MAX_PDUS; i++)
		if (g_pdus[i].msgType == type)
			n++;
	pthread_mutex_unlock(&g_lock);
	return n;
}

/* Waits until a client PDU of `type` arrives at index >= from; returns its index or SIZE_MAX. */
static size_t wait_type_since(size_t from, BYTE type, int seconds)
{
	struct timespec deadline;
	clock_gettime(CLOCK_REALTIME, &deadline);
	deadline.tv_sec += seconds;
	size_t found = SIZE_MAX;
	pthread_mutex_lock(&g_lock);
	int rc = 0;
	for (;;)
	{
		for (size_t i = from; i < g_pduCount && i < MAX_PDUS; i++)
		{
			if (g_pdus[i].msgType == type)
			{
				found = i;
				break;
			}
		}
		if (found != SIZE_MAX || rc == ETIMEDOUT)
			break;
		rc = pthread_cond_timedwait(&g_cond, &g_lock, &deadline);
	}
	pthread_mutex_unlock(&g_lock);
	return found;
}

/* ==================================================================================== *
 * The server side: FreeRDP's server encoder, its writes captured through the WTS API table.
 * ==================================================================================== */

static RdpsndServerContext* g_server = NULL;
static BYTE* g_serverOut = NULL;
static size_t g_serverOutLen = 0;
static size_t g_serverOutCap = 0;
static HANDLE g_serverEvent = NULL;
static WtsApiFunctionTable g_wts;

static BOOL WINAPI fake_wts_write(WINPR_ATTR_UNUSED HANDLE channel, PCHAR buffer, ULONG length, PULONG written)
{
	if (g_serverOutLen + length > g_serverOutCap)
	{
		size_t cap = g_serverOutCap ? g_serverOutCap : 65536;
		while (g_serverOutLen + length > cap)
			cap *= 2;
		BYTE* grown = realloc(g_serverOut, cap);
		if (!grown)
			return FALSE;
		g_serverOut = grown;
		g_serverOutCap = cap;
	}
	memcpy(g_serverOut + g_serverOutLen, buffer, length);
	g_serverOutLen += length;
	if (written)
		*written = length;
	return TRUE;
}

static HANDLE WINAPI fake_wts_open(WINPR_ATTR_UNUSED HANDLE server, WINPR_ATTR_UNUSED DWORD session,
                                   WINPR_ATTR_UNUSED LPSTR name)
{
	return (HANDLE)(uintptr_t)0x5D;
}

static BOOL WINAPI fake_wts_close(WINPR_ATTR_UNUSED HANDLE channel)
{
	return TRUE;
}

static BOOL WINAPI fake_wts_query(WINPR_ATTR_UNUSED HANDLE channel, WTS_VIRTUAL_CLASS cls, PVOID* buffer,
                                  DWORD* returned)
{
	if (cls != WTSVirtualEventHandle || !buffer || !returned)
		return FALSE;
	HANDLE* h = malloc(sizeof(HANDLE));
	if (!h)
		return FALSE;
	*h = g_serverEvent;
	*buffer = h;
	*returned = sizeof(HANDLE);
	return TRUE;
}

static VOID WINAPI fake_wts_free(PVOID memory)
{
	free(memory);
}

/* Feeds what the server encoder wrote to the channel, one PDU as one complete chunk. */
static BOOL feed_server_out(void)
{
	if (g_serverOutLen == 0 || !g_inst.openEvent)
		return FALSE;
	g_inst.openEvent(g_inst.userParam, g_inst.openHandle, CHANNEL_EVENT_DATA_RECEIVED, g_serverOut,
	                 (UINT32)g_serverOutLen, (UINT32)g_serverOutLen, CHANNEL_FLAG_FIRST | CHANNEL_FLAG_LAST);
	g_serverOutLen = 0;
	return TRUE;
}

typedef struct
{
	UINT16 tag;
	UINT16 channels;
	UINT32 rate;
	UINT16 bits;
	const char* label;
} Fmt;

static void fill_format(AUDIO_FORMAT* f, const Fmt* src)
{
	memset(f, 0, sizeof(*f));
	f->wFormatTag = src->tag;
	f->nChannels = src->channels;
	f->nSamplesPerSec = src->rate;
	f->wBitsPerSample = src->bits;
	if (src->tag == WAVE_FORMAT_PCM)
	{
		f->nBlockAlign = (UINT16)(src->channels * src->bits / 8);
		f->nAvgBytesPerSec = src->rate * f->nBlockAlign;
	}
	else
	{
		f->nBlockAlign = 2048;
		f->nAvgBytesPerSec = src->rate * src->channels / 2;
	}
}

/* The server's format list (Server Audio Formats and Version PDU), through the encoder's SendFormats. */
static BOOL srv_formats(const Fmt* fmts, size_t count)
{
	free(g_server->server_formats); /* the encoder frees this array with free() */
	g_server->server_formats = calloc(count ? count : 1, sizeof(AUDIO_FORMAT));
	if (!g_server->server_formats)
		return FALSE;
	for (size_t i = 0; i < count; i++)
		fill_format(&g_server->server_formats[i], &fmts[i]);
	g_server->num_server_formats = count;
	g_serverOutLen = 0;
	return g_server->SendFormats(g_server) == CHANNEL_RC_OK && feed_server_out();
}

static BOOL srv_training(UINT16 ts)
{
	g_serverOutLen = 0;
	return g_server->Training(g_server, ts, 0, NULL) == CHANNEL_RC_OK && feed_server_out();
}

/* One Wave2 PDU with `size` raw payload bytes (the encoder's SendSamples2, encoded branch). */
static BOOL srv_wave2(UINT16 formatNo, const BYTE* data, size_t size)
{
	g_server->clientVersion = CHANNEL_VERSION_WIN_8; /* SendSamples2 requires a Windows 8 client */
	g_serverOutLen = 0;
	return g_server->SendSamples2(g_server, formatNo, data, size, 0, 0) == CHANNEL_RC_OK && feed_server_out();
}

/* The barrier: a Training PDU; the channel answers it on its playback thread after every PDU fed
 * before it. FALSE: no answer within `seconds` (the playback thread stopped or hangs). */
static BOOL barrier(int seconds)
{
	static UINT16 ts = 0x100;
	const size_t from = pdu_mark();
	if (!srv_training(++ts))
		return FALSE;
	return wait_type_since(from, SNDC_TRAINING, seconds) != SIZE_MAX;
}

/* ==================================================================================== *
 * The backend: the prefix's own `mac` device, its Open / Play / SetVolume / Close replaced.
 * ==================================================================================== */

typedef struct
{
	unsigned openCalls;
	AUDIO_FORMAT openFormat;
	unsigned playCalls;
	size_t playSize;
	size_t playKept;
	BYTE play[PLAY_MAX];
	unsigned formatSupportedCalls;
	unsigned closeCalls;
} Recorder;

static pthread_mutex_t g_recLock = PTHREAD_MUTEX_INITIALIZER;
static Recorder g_rec;
static BOOL g_openFails = FALSE;
static rdpsndDevicePlugin* g_wrappedDevice = NULL; /* the device of the live instance, once wrapped */
static rdpsndDevicePlugin* g_registeredDevice = NULL; /* whatever the backend registered */
static pcFormatSupported g_realFormatSupported = NULL;
static PREGISTERRDPSNDDEVICE g_realRegister = NULL;
static FREERDP_LOAD_CHANNEL_ADDIN_ENTRY_FN g_prevProvider = NULL;
static BOOL g_wrapEnabled = TRUE; /* self-check 3 turns it off */

static BOOL rec_format_supported(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format)
{
	pthread_mutex_lock(&g_recLock);
	g_rec.formatSupportedCalls++;
	pthread_mutex_unlock(&g_recLock);
	return g_realFormatSupported(device, format);
}

static BOOL rec_open(WINPR_ATTR_UNUSED rdpsndDevicePlugin* device, const AUDIO_FORMAT* format,
                     WINPR_ATTR_UNUSED UINT32 latency)
{
	pthread_mutex_lock(&g_recLock);
	g_rec.openCalls++;
	if (format)
		g_rec.openFormat = *format;
	g_rec.openFormat.data = NULL;
	const BOOL fails = g_openFails;
	pthread_mutex_unlock(&g_recLock);
	return !fails;
}

static UINT rec_play(WINPR_ATTR_UNUSED rdpsndDevicePlugin* device, const BYTE* data, size_t size)
{
	pthread_mutex_lock(&g_recLock);
	g_rec.playCalls++;
	g_rec.playSize = size;
	g_rec.playKept = size < PLAY_MAX ? size : PLAY_MAX;
	if (data)
		memcpy(g_rec.play, data, g_rec.playKept);
	pthread_mutex_unlock(&g_recLock);
	return 0;
}

static BOOL rec_set_volume(WINPR_ATTR_UNUSED rdpsndDevicePlugin* device, WINPR_ATTR_UNUSED UINT32 value)
{
	return TRUE;
}

static void rec_close(WINPR_ATTR_UNUSED rdpsndDevicePlugin* device)
{
	pthread_mutex_lock(&g_recLock);
	g_rec.closeCalls++;
	pthread_mutex_unlock(&g_recLock);
}

static void rec_reset(void)
{
	pthread_mutex_lock(&g_recLock);
	memset(&g_rec, 0, sizeof(g_rec));
	g_openFails = FALSE;
	pthread_mutex_unlock(&g_recLock);
}

static void wrap_register(rdpsndPlugin* rdpsnd, rdpsndDevicePlugin* device)
{
	g_registeredDevice = device;
	if (device && g_wrapEnabled)
	{
		g_realFormatSupported = device->FormatSupported;
		device->FormatSupported = rec_format_supported;
		device->Open = rec_open;
		device->Play = rec_play;
		device->PlayEx = NULL;
		device->SetVolume = rec_set_volume;
		device->Close = rec_close;
		g_wrappedDevice = device;
	}
	g_realRegister(rdpsnd, device);
}

static UINT wrap_mac_entry(PFREERDP_RDPSND_DEVICE_ENTRY_POINTS points)
{
	PVIRTUALCHANNELENTRY real =
	    g_prevProvider(RDPSND_CHANNEL_NAME, "mac", NULL, FREERDP_ADDIN_CHANNEL_STATIC | FREERDP_ADDIN_CHANNEL_ENTRYEX);
	PFREERDP_RDPSND_DEVICE_ENTRY realEntry = WINPR_FUNC_PTR_CAST(real, PFREERDP_RDPSND_DEVICE_ENTRY);
	if (!realEntry || !points)
		return ERROR_INTERNAL_ERROR;
	FREERDP_RDPSND_DEVICE_ENTRY_POINTS mine = *points;
	g_realRegister = points->pRegisterRdpsndDevice;
	mine.pRegisterRdpsndDevice = wrap_register;
	return realEntry(&mine);
}

/* In front of FreeRDP's static addin provider: only the `mac` backend of rdpsnd is diverted. */
static PVIRTUALCHANNELENTRY wrap_provider(LPCSTR name, LPCSTR subsystem, LPCSTR type, DWORD flags)
{
	if (name && subsystem && strcmp(name, RDPSND_CHANNEL_NAME) == 0 && strcmp(subsystem, "mac") == 0)
	{
		PFREERDP_RDPSND_DEVICE_ENTRY mine = wrap_mac_entry;
		return WINPR_FUNC_PTR_CAST(mine, PVIRTUALCHANNELENTRY);
	}
	return g_prevProvider(name, subsystem, type, flags);
}

/* The safety gate: TRUE only when the live instance's device is the wrapped one. */
static BOOL device_is_silent(void)
{
	return g_registeredDevice && g_registeredDevice == g_wrappedDevice && g_registeredDevice->Open == rec_open &&
	       g_registeredDevice->Play == rec_play && g_registeredDevice->PlayEx == NULL;
}

/* ==================================================================================== *
 * Channel instances.
 * ==================================================================================== */

static const char* g_productArgv[MAX_ARGS];
static int g_productArgc = 0;

static const char* inst_open(int argc, const char* const* argv)
{
	if (getChannelError(g_context) != CHANNEL_RC_OK)
	{
		setChannelError(g_context, CHANNEL_RC_OK, "%s", "");
		(void)ResetEvent(getChannelErrorEventHandle(g_context));
	}
	memset(&g_inst, 0, sizeof(g_inst));
	g_wrappedDevice = NULL;
	g_registeredDevice = NULL;
	rec_reset();
	rdpSettings* settings = g_context->settings;
	while (freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME))
	{
		if (!freerdp_client_del_static_channel(settings, RDPSND_CHANNEL_NAME))
			return "could not remove the previous rdpsnd entry";
	}
	if (!freerdp_client_add_static_channel(settings, (size_t)argc, argv))
		return "freerdp_client_add_static_channel refused the argument vector";
	ADDIN_ARGV* args = freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME);
	if (!args)
		return "the rdpsnd entry is not in the static collection after the add";
	PVIRTUALCHANNELENTRYEX entryEx = WINPR_FUNC_PTR_CAST(
	    freerdp_channels_load_static_addin_entry(RDPSND_CHANNEL_NAME, NULL, NULL,
	                                             FREERDP_ADDIN_CHANNEL_STATIC | FREERDP_ADDIN_CHANNEL_ENTRYEX),
	    PVIRTUALCHANNELENTRYEX);
	if (!entryEx)
		return "the prefix has no built-in rdpsnd channel entry (VirtualChannelEntryEx)";
	CHANNEL_ENTRY_POINTS_FREERDP_EX entry = { 0 };
	entry.cbSize = sizeof(entry);
	entry.protocolVersion = VIRTUAL_CHANNEL_VERSION_WIN2000;
	entry.pVirtualChannelInitEx = fake_init_ex;
	entry.pVirtualChannelOpenEx = fake_open_ex;
	entry.pVirtualChannelCloseEx = fake_close_ex;
	entry.pVirtualChannelWriteEx = fake_write_ex;
	entry.MagicNumber = FREERDP_CHANNEL_MAGIC_NUMBER;
	entry.context = g_context;
	entry.pExtendedData = args; /* what the channel manager passes: the collection's entry */
	if (!entryEx((PCHANNEL_ENTRY_POINTS_EX)&entry, &g_inst.initHandle) || !g_inst.initEvent)
		return "the rdpsnd channel's VirtualChannelEntryEx failed";
	g_inst.live = TRUE;
	g_inst.initEvent(g_inst.userParam, &g_inst.initHandle, CHANNEL_EVENT_INITIALIZED, NULL, 0);
	if (getChannelError(g_context) != CHANNEL_RC_OK)
		return "CHANNEL_EVENT_INITIALIZED reported a channel error";
	g_inst.initEvent(g_inst.userParam, &g_inst.initHandle, CHANNEL_EVENT_CONNECTED, NULL, 0);
	g_inst.connected = TRUE;
	if (!g_inst.openEvent || getChannelError(g_context) != CHANNEL_RC_OK)
		return "CHANNEL_EVENT_CONNECTED did not open the channel (the backend did not load)";
	return NULL;
}

static void inst_close(void)
{
	if (g_inst.live && g_inst.connected)
		g_inst.initEvent(g_inst.userParam, &g_inst.initHandle, CHANNEL_EVENT_DISCONNECTED, NULL, 0);
	if (g_inst.live)
		g_inst.initEvent(g_inst.userParam, &g_inst.initHandle, CHANNEL_EVENT_TERMINATED, NULL, 0);
	memset(&g_inst, 0, sizeof(g_inst));
	g_wrappedDevice = NULL;
	g_registeredDevice = NULL;
}

/* ==================================================================================== *
 * The Client Audio Formats PDU, decoded with FreeRDP's audio_format_read.
 * ==================================================================================== */

typedef struct
{
	BOOL ok;
	UINT32 flags;
	UINT16 version;
	UINT16 count;
	AUDIO_FORMAT formats[32];
} ClientFormats;

static BOOL parse_client_formats(const BYTE* bytes, size_t length, ClientFormats* out)
{
	memset(out, 0, sizeof(*out));
	if (length < 24 || bytes[0] != SNDC_FORMATS)
		return FALSE;
	wStream sbuffer = { 0 };
	wStream* s = Stream_StaticConstInit(&sbuffer, bytes + 4, length - 4);
	Stream_Read_UINT32(s, out->flags);
	Stream_Seek_UINT32(s); /* dwVolume */
	Stream_Seek_UINT32(s); /* dwPitch */
	Stream_Seek_UINT16(s); /* wDGramPort */
	Stream_Read_UINT16(s, out->count);
	Stream_Seek_UINT8(s); /* cLastBlockConfirmed */
	Stream_Read_UINT16(s, out->version);
	Stream_Seek_UINT8(s); /* bPad */
	if (out->count > ARRAYSIZE(out->formats))
		return FALSE;
	for (UINT16 i = 0; i < out->count; i++)
	{
		if (!audio_format_read(s, &out->formats[i]))
			return FALSE;
		free(out->formats[i].data);
		out->formats[i].data = NULL;
	}
	out->ok = Stream_GetRemainingLength(s) == 0;
	return out->ok;
}

/* Sends `fmts` and returns the client's answer (FALSE: no Client Audio Formats PDU came back). */
static BOOL exchange_formats(const Fmt* fmts, size_t count, ClientFormats* answer)
{
	const size_t from = pdu_mark();
	if (!srv_formats(fmts, count))
		return FALSE;
	const size_t at = wait_type_since(from, SNDC_FORMATS, BARRIER_SECONDS);
	if (at == SIZE_MAX)
		return FALSE;
	ClientPdu copy;
	pthread_mutex_lock(&g_lock);
	copy = g_pdus[at];
	pthread_mutex_unlock(&g_lock);
	if (copy.length > BODY_MAX)
		return FALSE;
	return parse_client_formats(copy.bytes, copy.length, answer);
}

static BOOL same_format(const AUDIO_FORMAT* a, const Fmt* b)
{
	return a->wFormatTag == b->tag && a->nChannels == b->channels && a->nSamplesPerSec == b->rate &&
	       a->wBitsPerSample == b->bits;
}

/* Index of `f` in the client's answer, or -1. */
static int answer_index(const ClientFormats* answer, const Fmt* f)
{
	for (UINT16 i = 0; i < answer->count; i++)
		if (same_format(&answer->formats[i], f))
			return (int)i;
	return -1;
}

/* The representative server table (Q1). `expectProduct` is what the On mode's client offers back;
 * `expectFake` what an Off connection's `rdpsnd sys:fake` offers back; `expectNoChannelFilter` what
 * the vector without channel:2 offers back. */
typedef struct
{
	Fmt fmt;
	BOOL expectProduct;
	BOOL expectFake;
	BOOL expectNoChannelFilter;
} Row;

static const Row g_table[] = {
	{ { WAVE_FORMAT_PCM, 2, 44100, 16, "PCM 16-bit stereo 44.1 kHz" }, TRUE, TRUE, TRUE },
	{ { WAVE_FORMAT_PCM, 2, 48000, 16, "PCM 16-bit stereo 48 kHz" }, TRUE, TRUE, TRUE },
	{ { WAVE_FORMAT_PCM, 1, 44100, 16, "PCM 16-bit mono 44.1 kHz" }, FALSE, TRUE, TRUE },
	{ { WAVE_FORMAT_PCM, 2, 44100, 8, "PCM 8-bit stereo 44.1 kHz" }, TRUE, TRUE, TRUE },
	{ { WAVE_FORMAT_PCM, 1, 22050, 8, "PCM 8-bit mono 22.05 kHz" }, FALSE, TRUE, TRUE },
	{ { WAVE_FORMAT_PCM, 2, 22050, 16, "PCM 16-bit stereo 22.05 kHz" }, TRUE, TRUE, TRUE },
	{ { WAVE_FORMAT_ADPCM, 2, 44100, 4, "MS ADPCM stereo 44.1 kHz" }, FALSE, TRUE, FALSE },
	{ { WAVE_FORMAT_DVI_ADPCM, 2, 22050, 4, "IMA ADPCM stereo 22.05 kHz" }, FALSE, TRUE, FALSE },
	{ { WAVE_FORMAT_AAC_MS, 2, 48000, 16, "AAC stereo 48 kHz" }, FALSE, TRUE, FALSE },
};
#define TABLE_ROWS ARRAYSIZE(g_table)

static Fmt g_tableFmts[TABLE_ROWS];

typedef enum
{
	EXPECT_PRODUCT,
	EXPECT_FAKE,
	EXPECT_NO_CHANNEL_FILTER
} ExpectColumn;

static BOOL row_expect(size_t i, ExpectColumn col)
{
	switch (col)
	{
		case EXPECT_PRODUCT:
			return g_table[i].expectProduct;
		case EXPECT_FAKE:
			return g_table[i].expectFake;
		default:
			return g_table[i].expectNoChannelFilter;
	}
}

/* Compares an answer with one column, format by format and in the server's order; appends to the
 * why-text and returns the number of mismatches. `flip` (self-check 1) inverts one expectation. */
static size_t compare_answer(const ClientFormats* answer, ExpectColumn col, int flip)
{
	size_t mismatches = 0;
	size_t expected = 0;
	int last = -1;
	for (size_t i = 0; i < TABLE_ROWS; i++)
	{
		BOOL want = row_expect(i, col);
		if ((int)i == flip)
			want = !want;
		const int at = answer_index(answer, &g_table[i].fmt);
		if (want)
			expected++;
		if (want != (at >= 0))
		{
			why("%s %s, expected %s", g_table[i].fmt.label, at >= 0 ? "offered" : "not offered",
			    want ? "offered" : "not offered");
			mismatches++;
		}
		if (at >= 0)
		{
			if (at < last)
			{
				why("%s out of the server's order", g_table[i].fmt.label);
				mismatches++;
			}
			last = at;
		}
	}
	if (answer->count != expected)
	{
		why("the answer holds %u formats, expected %zu", (unsigned)answer->count, expected);
		mismatches++;
	}
	return mismatches;
}

static void print_table(const char* title, const ClientFormats* answer, const AUDIO_FORMAT* filter)
{
	(void)printf("  %s:\n", title);
	for (size_t i = 0; i < TABLE_ROWS; i++)
	{
		AUDIO_FORMAT f;
		fill_format(&f, &g_table[i].fmt);
		const int compat = filter ? (audio_format_compatible(filter, &f) ? 1 : 0) : -1;
		(void)printf("    %-30s compat=%2d dsp_decodes=%d offered=%s\n", g_table[i].fmt.label, compat,
		             freerdp_dsp_supports_format(&f, FALSE) ? 1 : 0,
		             answer_index(answer, &g_table[i].fmt) >= 0 ? "yes" : "no");
	}
}

/* ==================================================================================== *
 * Cases.
 * ==================================================================================== */

static AUDIO_FORMAT g_productFilter; /* what rdpsnd_process_addin_args makes of the product vector */

static void case_product_loads(size_t n)
{
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err)
	{
		if (!g_registeredDevice)
			harness(FALSE, "no backend registered a device for sys:mac (the provider wrap did not take)");
		else if (!device_is_silent())
			harness(FALSE, "the registered device is not the wrapped mac device (the provider wrap did not take)");
		if (getChannelError(g_context) != CHANNEL_RC_OK)
			why("channel error %u after connect", getChannelError(g_context));
	}
	inst_close();
	finish(n, "product vector: channel connects, sys:mac backend wrapped");
}

static void case_product_table(size_t n)
{
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err)
	{
		if (!exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
			why("no well-formed Client Audio Formats PDU came back");
		else
		{
			(void)compare_answer(&answer, EXPECT_PRODUCT, -1);
			print_table("Q1 product vector (as read from the source, see the vector line above)", &answer, &g_productFilter);
		}
	}
	inst_close();
	finish(n, "Q1 product vector: offered = 2-channel PCM of any rate/depth");
}

static void case_product_header(size_t n)
{
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err)
	{
		const size_t from = pdu_mark();
		if (!exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
			why("no well-formed Client Audio Formats PDU came back");
		else
		{
			if (answer.flags != (TSSNDCAPS_ALIVE | TSSNDCAPS_VOLUME))
				why("dwFlags 0x%x, expected ALIVE|VOLUME", answer.flags);
			if (answer.version != CHANNEL_VERSION_WIN_8)
				why("wVersion %u, expected %u", answer.version, CHANNEL_VERSION_WIN_8);
			if (!barrier(BARRIER_SECONDS))
				why("the playback thread did not answer a Training PDU");
			if (count_type_since(from, SNDC_QUALITYMODE) != 1)
				why("%zu Quality Mode PDUs, expected 1", count_type_since(from, SNDC_QUALITYMODE));
		}
	}
	inst_close();
	finish(n, "Q1 product vector: header ALIVE|VOLUME, version 8, one quality mode");
}

static void case_eight_bit_only(size_t n)
{
	static const Fmt only[] = { { WAVE_FORMAT_PCM, 2, 44100, 8, "PCM 8-bit stereo 44.1 kHz" } };
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err)
	{
		if (!exchange_formats(only, 1, &answer))
			why("no well-formed Client Audio Formats PDU came back");
		else if (answer.count != 1 || !same_format(&answer.formats[0], &only[0]))
			why("the 8-bit stereo format was not offered back alone (%u formats)", (unsigned)answer.count);
	}
	inst_close();
	finish(n, "Q2 8-bit stereo alone is offered back (channel:2 is no depth filter)");
}

/* Plays one wave of `payload` in the format `want` on a fresh product instance; the recorder holds
 * the Open format and the Play bytes afterwards. Returns FALSE (and says why) when it could not. */
static BOOL play_one(const Fmt* want, const BYTE* payload, size_t size)
{
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (err)
		return FALSE;
	if (!exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
	{
		why("no well-formed Client Audio Formats PDU came back");
		return FALSE;
	}
	const int index = answer_index(&answer, want);
	if (index < 0)
	{
		why("%s was not offered back, so the host cannot pick it", want->label);
		return FALSE;
	}
	if (!device_is_silent())
	{
		harness(FALSE, "safety gate: the device is not the wrapped one, no wave fed");
		return FALSE;
	}
	if (!srv_wave2((UINT16)index, payload, size))
	{
		harness(FALSE, "the server encoder did not produce the Wave2 PDU");
		return FALSE;
	}
	if (!barrier(BARRIER_SECONDS))
	{
		why("the playback thread did not answer after the wave");
		return FALSE;
	}
	return TRUE;
}

static void case_eight_bit_played(size_t n)
{
	static const Fmt want = { WAVE_FORMAT_PCM, 2, 44100, 8, "PCM 8-bit stereo 44.1 kHz" };
	static BYTE payload[4096];
	memset(payload, 0x80, sizeof(payload)); /* 8-bit PCM silence (unsigned, mid-scale) */
	if (play_one(&want, payload, sizeof(payload)))
	{
		pthread_mutex_lock(&g_recLock);
		const Recorder r = g_rec;
		pthread_mutex_unlock(&g_recLock);
		if (r.openCalls != 1)
			why("Open called %u times", r.openCalls);
		if (r.openFormat.wFormatTag != WAVE_FORMAT_PCM || r.openFormat.wBitsPerSample != 16 ||
		    r.openFormat.nChannels != 2 || r.openFormat.nSamplesPerSec != 44100)
			why("Open format tag %u %u-bit %u ch %u Hz, expected PCM 16-bit 2 ch 44100 Hz",
			    r.openFormat.wFormatTag, r.openFormat.wBitsPerSample, r.openFormat.nChannels,
			    r.openFormat.nSamplesPerSec);
		if (r.playCalls != 1 || r.playSize != sizeof(payload) || memcmp(r.play, payload, sizeof(payload)) != 0)
			why("Play got %u calls, %zu bytes; expected the 4096 8-bit bytes unchanged", r.playCalls, r.playSize);
		/* What rdpsnd_mac_play's step and loop make of those bytes (replicated arithmetic, not run):
		 * frames of 2 * nChannels bytes, each pair a little-endian int16 / 32768 (rdpsnd_mac.m). */
		const size_t macFrames = r.playSize / (2u * 2u);
		const float macValue = (float)(int16_t)((uint16_t)r.play[0] | ((uint16_t)r.play[1] << 8)) / 32768.0f;
		(void)printf("  Q2: Open %u-bit %u ch %u Hz (nBlockAlign %u, nAvgBytesPerSec %u); Play %zu bytes, "
		             "unchanged; mac arithmetic: %zu frames (the wave holds %zu), 8-bit silence -> %.4f\n",
		             r.openFormat.wBitsPerSample, r.openFormat.nChannels, r.openFormat.nSamplesPerSec,
		             r.openFormat.nBlockAlign, r.openFormat.nAvgBytesPerSec, r.playSize, macFrames,
		             r.playSize / 2u, (double)macValue);
	}
	inst_close();
	finish(n, "Q2 8-bit picked: device opened 16-bit, 8-bit bytes passed raw");
}

static void case_rate_played(size_t n, UINT32 rate, const char* name)
{
	const Fmt want = { WAVE_FORMAT_PCM, 2, rate, 16, rate == 48000 ? "PCM 16-bit stereo 48 kHz" : "PCM 16-bit stereo 22.05 kHz" };
	static BYTE payload[4096]; /* 16-bit silence */
	memset(payload, 0, sizeof(payload));
	if (play_one(&want, payload, sizeof(payload)))
	{
		pthread_mutex_lock(&g_recLock);
		const Recorder r = g_rec;
		pthread_mutex_unlock(&g_recLock);
		if (r.openCalls != 1 || r.openFormat.nSamplesPerSec != rate || r.openFormat.wBitsPerSample != 16 ||
		    r.openFormat.nChannels != 2)
			why("Open %u calls, %u Hz %u-bit %u ch; expected one, %u Hz 16-bit 2 ch", r.openCalls,
			    r.openFormat.nSamplesPerSec, r.openFormat.wBitsPerSample, r.openFormat.nChannels, rate);
		if (r.playCalls != 1 || r.playSize != sizeof(payload))
			why("Play %u calls, %zu bytes; expected one of 4096", r.playCalls, r.playSize);
		(void)printf("  Q3: picked %u Hz -> Open %u Hz, Play %zu bytes (no conversion on the way)\n", rate,
		             r.openFormat.nSamplesPerSec, r.playSize);
	}
	inst_close();
	finish(n, name);
}

/* ---- AVFoundation probes in a child process ---- */

/* g_realHasOutputDevice: what CoreAudio says. g_hasOutputDevice: what the judgement uses -- the
 * same, unless the TEST-ONLY switch RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE=1 forces it to "absent" in
 * this process (the system's sound settings are never touched); the verdict line then says so. */
static BOOL g_realHasOutputDevice = FALSE;
static BOOL g_hasOutputDevice = FALSE;
static BOOL g_testNoDevice = FALSE;
static unsigned g_probeSpawns = 0;
static pid_t g_lastProbePid = 0;

/* Asks CoreAudio for the default output device. Returns the query's OSStatus; only with noErr is
 * *present meaningful. "No device" holds only for a successful query that names
 * kAudioObjectUnknown -- a failed query is an error, never an absent device. */
static OSStatus default_output_device_query(BOOL* present)
{
	AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultOutputDevice,
		                                   kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
	AudioDeviceID device = kAudioObjectUnknown;
	UInt32 size = sizeof(device);
	const OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device);
	*present = (st == noErr && device != kAudioObjectUnknown);
	return st;
}

static char g_self[PATH_MAX];

#define PROBE_SPAWN_FAILED (-1)
#define PROBE_TIMED_OUT (-2)

/* Runs `self --av-probe mode` with an upper bound of `seconds`, collecting its stdout into `out`.
 * Returns the exit code, 128 + signal, PROBE_SPAWN_FAILED, or PROBE_TIMED_OUT (the child was
 * killed and reaped). */
static int run_probe(const char* mode, char* out, size_t outSize, int seconds)
{
	out[0] = '\0';
	int fds[2];
	if (pipe(fds) != 0)
		return PROBE_SPAWN_FAILED;
	posix_spawn_file_actions_t actions;
	posix_spawn_file_actions_init(&actions);
	posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
	posix_spawn_file_actions_addclose(&actions, fds[0]);
	posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
	char* argv[] = { g_self, "--av-probe", (char*)mode, NULL };
	pid_t pid = 0;
	const int rc = posix_spawn(&pid, g_self, &actions, NULL, argv, environ);
	posix_spawn_file_actions_destroy(&actions);
	close(fds[1]);
	if (rc != 0)
	{
		close(fds[0]);
		return PROBE_SPAWN_FAILED;
	}
	g_probeSpawns++;
	g_lastProbePid = pid;
	struct timespec start;
	clock_gettime(CLOCK_MONOTONIC, &start);
	size_t used = 0;
	BOOL timedOut = FALSE;
	for (;;)
	{
		struct timespec now;
		clock_gettime(CLOCK_MONOTONIC, &now);
		const long elapsedMs = (long)(now.tv_sec - start.tv_sec) * 1000L + (now.tv_nsec - start.tv_nsec) / 1000000L;
		const long leftMs = (long)seconds * 1000L - elapsedMs;
		if (leftMs <= 0)
		{
			timedOut = TRUE;
			break;
		}
		struct pollfd pfd = { fds[0], POLLIN, 0 };
		const int ready = poll(&pfd, 1, (int)leftMs);
		if (ready < 0 && errno == EINTR)
			continue;
		if (ready <= 0)
		{
			timedOut = ready == 0;
			break;
		}
		char sink[512];
		char* dst = (used + 1 < outSize) ? out + used : sink;
		const size_t room = (used + 1 < outSize) ? outSize - used - 1 : sizeof(sink);
		const ssize_t got = read(fds[0], dst, room);
		if (got <= 0)
			break; /* EOF: the child closed its stdout (it exited) */
		if (dst != sink)
			used += (size_t)got;
	}
	out[used] = '\0';
	close(fds[0]);
	if (timedOut)
		(void)kill(pid, SIGKILL);
	int status = 0;
	if (waitpid(pid, &status, 0) != pid)
		return PROBE_SPAWN_FAILED;
	if (timedOut)
		return PROBE_TIMED_OUT;
	if (WIFEXITED(status))
		return WEXITSTATUS(status);
	return 128 + (WIFSIGNALED(status) ? WTERMSIG(status) : 0);
}

static BOOL probe_value(const char* out, const char* key, char* value, size_t valueSize)
{
	char needle[128];
	(void)snprintf(needle, sizeof(needle), "av: %s=", key);
	for (const char* at = strstr(out, needle); at; at = strstr(at + 1, needle))
	{
		if (at != out && at[-1] != '\n')
			continue; /* only at the start of a line */
		at += strlen(needle);
		size_t i = 0;
		while (at[i] && at[i] != '\n' && i + 1 < valueSize)
		{
			value[i] = at[i];
			i++;
		}
		value[i] = '\0';
		return TRUE;
	}
	return FALSE;
}

typedef struct
{
	const char* key;
	const char* want;
} ProbeExpect;

static const ProbeExpect g_manualExpect[] = {
	{ "manual.player_rate", "44100" },
	{ "manual.out_frames_44100", "4800" },
	{ "manual.out_frames_48000", "4800" },
	{ "manual.out_frames_22050", "4800" },
};
static const ProbeExpect g_graphExpect[] = {
	{ "graph.player_rate", "44100" },           { "graph.player_channels", "2" },
	{ "graph.schedule_2ch_44100", "accepted" }, { "graph.schedule_2ch_48000", "accepted" },
	{ "graph.schedule_2ch_22050", "accepted" }, { "graph.schedule_1ch_44100", "raised" },
	{ "graph.engine_running", "0" },
};

/* Full-string comparison of every expected reading; appends to the why-text; returns mismatches. */
static size_t probe_mismatches(const char* mode, const char* out)
{
	const BOOL manual = strcmp(mode, "manual") == 0;
	const ProbeExpect* table = manual ? g_manualExpect : g_graphExpect;
	const size_t rows = manual ? ARRAYSIZE(g_manualExpect) : ARRAYSIZE(g_graphExpect);
	size_t mismatches = 0;
	for (size_t i = 0; i < rows; i++)
	{
		char value[64];
		if (!probe_value(out, table[i].key, value, sizeof(value)))
		{
			why("%s missing", table[i].key);
			mismatches++;
		}
		else if (strcmp(value, table[i].want) != 0)
		{
			why("%s=%s, expected %s", table[i].key, value, table[i].want);
			mismatches++;
		}
	}
	return mismatches;
}

typedef enum
{
	PROBE_OK,
	PROBE_SKIP,
	PROBE_FAIL
} ProbeVerdict;

/* The judgement of one probe run (gate r1 I-1):
 *   - exit 0: the readings decide, with or without a device (the graph probe is only started with
 *     a device; the manual probe renders offline and needs none);
 *   - a skip has exactly one shape: no default output device, exit 3, and the probe's own line
 *     "<mode>.exception=1" (AVFoundation raised while building the graph);
 *   - anything else -- another exit code, a signal, a timeout, a failed spawn, exit 3 with a device
 *     present or without the marker -- is a FAIL. */
static ProbeVerdict judge_probe(const char* mode, int rc, const char* out, BOOL hasDevice, int boundSeconds)
{
	if (rc == 0)
		return probe_mismatches(mode, out) == 0 ? PROBE_OK : PROBE_FAIL;
	char key[64];
	char value[16];
	(void)snprintf(key, sizeof(key), "%s.exception", mode);
	if (!hasDevice && rc == 3 && probe_value(out, key, value, sizeof(value)) && strcmp(value, "1") == 0)
		return PROBE_SKIP;
	if (rc == PROBE_TIMED_OUT)
		why("the %s probe did not finish within %d s and was killed", mode, boundSeconds);
	else if (rc == PROBE_SPAWN_FAILED)
		why("the %s probe could not be started", mode);
	else if (rc >= 128)
		why("the %s probe was ended by signal %d", mode, rc - 128);
	else
		why("the %s probe exited %d (%s output device, %s exception line)", mode, rc,
		    hasDevice ? "with an" : "without an", probe_value(out, key, value, sizeof(value)) ? "with an" : "no");
	return PROBE_FAIL;
}

/* One probe case without the case bookkeeping: without a device the graph probe (it needs the
 * output unit) is not started at all. */
static ProbeVerdict probe_case_verdict(const char* mode, BOOL hasDevice, char* out, size_t outSize,
                                       const char** skipReason)
{
	out[0] = '\0';
	if (strcmp(mode, "graph") == 0 && !hasDevice)
	{
		*skipReason = "no default output device: the graph probe needs the output unit and was not started";
		return PROBE_SKIP;
	}
	const int rc = run_probe(mode, out, outSize, PROBE_SECONDS);
	const ProbeVerdict v = judge_probe(mode, rc, out, hasDevice, PROBE_SECONDS);
	if (v == PROBE_SKIP)
		*skipReason = "no default output device and AVFoundation raised while building the graph";
	return v;
}

static void case_av_probe(size_t n, const char* mode, const char* name)
{
	char out[4096];
	const char* skipReason = NULL;
	const ProbeVerdict v = probe_case_verdict(mode, g_hasOutputDevice, out, sizeof(out), &skipReason);
	if (v == PROBE_SKIP)
		g_skipReason = skipReason;
	for (const char* line = out; line && *line;)
	{
		const char* end = strchr(line, '\n');
		(void)printf("  %.*s\n", end ? (int)(end - line) : (int)strlen(line), line);
		line = end ? end + 1 : NULL;
	}
	finish(n, name);
}

/* ---- Q4: the device fails to open ---- */

static size_t heap_in_use(void)
{
	return mstats().bytes_used;
}

static void case_open_failure(size_t n)
{
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err && !exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
		why("no well-formed Client Audio Formats PDU came back");
	else if (!err && !device_is_silent())
		harness(FALSE, "safety gate: the device is not the wrapped one, no wave fed");
	else if (!err)
	{
		static BYTE payload[Q4_WAVE_BYTES];
		memset(payload, 0, sizeof(payload));
		pthread_mutex_lock(&g_recLock);
		g_openFails = TRUE;
		pthread_mutex_unlock(&g_recLock);
		const size_t from = pdu_mark();
		harness(srv_wave2(0, payload, 4096), "the server encoder did not produce the Wave2 PDU");
		const BOOL answered = barrier(STALL_SECONDS);
		const size_t before = heap_in_use();
		for (unsigned i = 0; i < Q4_WAVES; i++)
			harness(srv_wave2(0, payload, sizeof(payload)), "the server encoder did not produce a Wave2 PDU");
		const BOOL answeredAfter = barrier(STALL_SECONDS);
		const size_t after = heap_in_use();
		pthread_mutex_lock(&g_recLock);
		const Recorder r = g_rec;
		pthread_mutex_unlock(&g_recLock);
		const size_t fed = (size_t)Q4_WAVES * sizeof(payload);
		const size_t grown = after > before ? after - before : 0;
		if (answered || answeredAfter)
			why("the playback thread still answers after the failed Open");
		if (r.openCalls != 1)
			why("Open called %u times, expected exactly the one failed call", r.openCalls);
		if (r.playCalls != 0)
			why("Play called %u times", r.playCalls);
		if (count_type_since(from, SNDC_WAVECONFIRM) != 0)
			why("%zu Wave Confirm PDUs after the failure", count_type_since(from, SNDC_WAVECONFIRM));
		if (getChannelError(g_context) != CHANNEL_RC_OK)
			why("a channel error (%u) was raised, the recorded fact is that none is", getChannelError(g_context));
		if (grown < fed * 9 / 10)
			why("the heap grew by %zu bytes for %zu fed, expected the fed bytes to be retained", grown, fed);
		(void)printf("  Q4: Open fails once -> no Training answer, %u Play, %zu Wave Confirm, channel error %u; "
		             "%u waves (%zu payload bytes) fed after it, heap +%zu bytes\n",
		             r.playCalls, count_type_since(from, SNDC_WAVECONFIRM), getChannelError(g_context), Q4_WAVES,
		             fed, grown);
	}
	inst_close();
	finish(n, "Q4 Open fails: playback thread ends, later waves pile up");
}

static void case_open_control(size_t n)
{
	ClientFormats answer;
	const char* err = inst_open(g_productArgc, g_productArgv);
	harness(err == NULL, err ? err : "");
	if (!err && !exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
		why("no well-formed Client Audio Formats PDU came back");
	else if (!err && !device_is_silent())
		harness(FALSE, "safety gate: the device is not the wrapped one, no wave fed");
	else if (!err)
	{
		static BYTE payload[Q4_WAVE_BYTES];
		memset(payload, 0, sizeof(payload));
		const size_t from = pdu_mark();
		harness(srv_wave2(0, payload, 4096), "the server encoder did not produce the Wave2 PDU");
		if (!barrier(BARRIER_SECONDS))
			why("no Training answer after the first wave");
		const size_t before = heap_in_use();
		BOOL all = TRUE;
		for (unsigned i = 0; i < Q4_WAVES; i++)
		{
			harness(srv_wave2(0, payload, sizeof(payload)), "the server encoder did not produce a Wave2 PDU");
			if ((i % 16u) == 15u)
				all = barrier(BARRIER_SECONDS) && all;
		}
		all = barrier(BARRIER_SECONDS) && all;
		const size_t after = heap_in_use();
		const size_t fed = (size_t)Q4_WAVES * sizeof(payload);
		const size_t grown = after > before ? after - before : 0;
		const size_t confirms = count_type_since(from, SNDC_WAVECONFIRM);
		if (!all)
			why("the playback thread missed a Training answer");
		if (confirms != 2u * (Q4_WAVES + 1u))
			why("%zu Wave Confirm PDUs, expected %u", confirms, 2u * (Q4_WAVES + 1u));
		if (grown > fed / 4)
			why("the heap grew by %zu bytes for %zu fed with a working device", grown, fed);
		(void)printf("  Q4 control: %zu Wave Confirm, heap +%zu bytes for %zu fed\n", confirms, grown, fed);
	}
	inst_close();
	finish(n, "Q4 control: device opens, thread answers, heap stays flat");
}

static void case_table_for(size_t n, const char* const* argv, int argc, ExpectColumn col, const char* title,
                           const char* name)
{
	ClientFormats answer;
	const char* err = inst_open(argc, argv);
	harness(err == NULL, err ? err : "");
	if (!err)
	{
		if (!exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
			why("no well-formed Client Audio Formats PDU came back");
		else
		{
			(void)compare_answer(&answer, col, -1);
			print_table(title, &answer, NULL);
		}
	}
	inst_close();
	finish(n, name);
}

/* Without format:1 the table is the product's -- in THIS build the filter's tag has no effect on
 * the table (no dsp decoder for a non-PCM tag, and mac's FormatSupported takes PCM only). */
static void case_without_format_tag(size_t n)
{
	const char* argv[MAX_ARGS];
	int argc = 0;
	for (int i = 0; i < g_productArgc; i++)
		if (strncmp(g_productArgv[i], "format:", 7) != 0)
			argv[argc++] = g_productArgv[i];
	if (argc == g_productArgc)
		harness(FALSE, "the product vector has no format: argument to drop");
	case_table_for(n, argv, argc, EXPECT_PRODUCT, "without format:1",
	               "vector without format:1 offers the same (no discrimination)");
}

/* ==================================================================================== *
 * Self-checks.
 * ==================================================================================== */

static unsigned g_selfRanMask = 0;
static unsigned g_selfPassMask = 0;

/* Every self-check reports here, by number, from inside its own body: the counts in the verdict are
 * the bits set, so a self-check that is not run cannot be counted (gate r1 m-5). */
static void self_done(unsigned id, BOOL ok, const char* what)
{
	g_selfRanMask |= 1u << id;
	if (ok)
		g_selfPassMask |= 1u << id;
	(void)printf("self-check %u: %s -> %s\n", id, what, ok ? "ok" : "FAILED");
	(void)fflush(stdout);
}

static unsigned popcount_u(unsigned v)
{
	unsigned c = 0;
	for (; v; v &= v - 1)
		c++;
	return c;
}

/* 1: the comparator reports a flipped expectation and two formats out of the server's order (on a
 * real answer). */
static void selfcheck_comparator(void)
{
	ClientFormats answer;
	BOOL ok = FALSE;
	if (inst_open(g_productArgc, g_productArgv) == NULL && exchange_formats(g_tableFmts, TABLE_ROWS, &answer))
	{
		g_why[0] = '\0';
		const size_t straight = compare_answer(&answer, EXPECT_PRODUCT, -1);
		g_why[0] = '\0';
		const size_t flipped = compare_answer(&answer, EXPECT_PRODUCT, 3);
		g_why[0] = '\0';
		size_t swapped = 0;
		BOOL orderNamed = FALSE;
		if (answer.count >= 2)
		{
			ClientFormats reordered = answer;
			reordered.formats[0] = answer.formats[1];
			reordered.formats[1] = answer.formats[0];
			swapped = compare_answer(&reordered, EXPECT_PRODUCT, -1);
			orderNamed = strstr(g_why, "out of the server's order") != NULL;
		}
		g_why[0] = '\0';
		ok = straight == 0 && flipped > 0 && swapped > 0 && orderNamed;
	}
	inst_close();
	self_done(1, ok, "a flipped expectation and a swapped order are reported");
}

/* 2: the heap meter sees a retained 4 MiB block (so Q4's heap reading can show retention). */
static void selfcheck_heap_meter(void)
{
	const size_t before = heap_in_use();
	const size_t size = 4u * 1024u * 1024u;
	volatile BYTE* block = malloc(size);
	BOOL ok = FALSE;
	if (block)
	{
		for (size_t i = 0; i < size; i += 4096)
			block[i] = 1;
		const size_t after = heap_in_use();
		ok = after > before && after - before >= size;
		free((void*)block);
	}
	self_done(2, ok, "the heap meter sees a retained 4 MiB block");
}

/* 3: with the wrapping off, the safety gate refuses the device (no wave is ever fed here). */
static void selfcheck_gate(void)
{
	g_wrapEnabled = FALSE;
	const char* err = inst_open(g_productArgc, g_productArgv);
	const BOOL registered = g_registeredDevice != NULL;
	const BOOL refused = !device_is_silent();
	inst_close();
	g_wrapEnabled = TRUE;
	self_done(3, err == NULL && registered && refused, "an unwrapped mac device is refused by the safety gate");
}

/* 4: the barrier reports a stalled thread: a Training PDU that is never fed gets no answer. */
static void selfcheck_barrier(void)
{
	BOOL ok = FALSE;
	if (inst_open(g_productArgc, g_productArgv) == NULL)
	{
		const size_t from = pdu_mark();
		g_serverOutLen = 0;
		const BOOL made = g_server->Training(g_server, 0x7777, 0, NULL) == CHANNEL_RC_OK;
		g_serverOutLen = 0; /* dropped, never fed */
		const BOOL silent = wait_type_since(from, SNDC_TRAINING, 1) == SIZE_MAX;
		ok = made && silent && barrier(BARRIER_SECONDS);
	}
	inst_close();
	self_done(4, ok, "an unfed Training PDU gets no answer, a fed one does");
}

/* 5: the no-device skip paths, really taken: without a device the graph probe is not started
 * (no spawn) and is a skip; a spawned child that prints the exception line and exits 3 is a skip
 * without a device and a FAIL with one. */
static void selfcheck_no_device_skips(void)
{
	char out[1024];
	const char* reason = NULL;
	const unsigned spawnsBefore = g_probeSpawns;
	const ProbeVerdict graph = probe_case_verdict("graph", FALSE, out, sizeof(out), &reason);
	const BOOL notStarted = g_probeSpawns == spawnsBefore;
	const int rc = run_probe("selftest-exception", out, sizeof(out), PROBE_SECONDS);
	const ProbeVerdict without = judge_probe("manual", rc, out, FALSE, PROBE_SECONDS);
	const ProbeVerdict with = judge_probe("manual", rc, out, TRUE, PROBE_SECONDS);
	g_why[0] = '\0';
	(void)printf("  no device: graph -> %s (spawned %s); exception child rc=%d -> %s without, %s with a device\n",
	             graph == PROBE_SKIP ? "skip" : "not skip", notStarted ? "no" : "yes", rc,
	             without == PROBE_SKIP ? "skip" : "not skip", with == PROBE_FAIL ? "FAIL" : "not FAIL");
	self_done(5, graph == PROBE_SKIP && notStarted && rc == 3 && without == PROBE_SKIP && with == PROBE_FAIL,
	          "no device: graph not started and skipped; exception exit 3 skips only without a device");
}

/* 6: a crashing probe child is a FAIL with and without a device. */
static void selfcheck_crash_fails(void)
{
	char out[1024];
	const int rc = run_probe("selftest-crash", out, sizeof(out), PROBE_SECONDS);
	const ProbeVerdict without = judge_probe("manual", rc, out, FALSE, PROBE_SECONDS);
	const ProbeVerdict with = judge_probe("manual", rc, out, TRUE, PROBE_SECONDS);
	g_why[0] = '\0';
	(void)printf("  crash child rc=%d -> %s without, %s with a device\n", rc, without == PROBE_FAIL ? "FAIL" : "not FAIL",
	             with == PROBE_FAIL ? "FAIL" : "not FAIL");
	self_done(6, rc == 128 + SIGABRT && without == PROBE_FAIL && with == PROBE_FAIL,
	          "a crashing probe is a FAIL with and without a device");
}

/* 7: the readings comparator: the expected readings pass, near misses fail, with and without a
 * device (a probe that exited 0 is judged by its readings alone). */
static void selfcheck_readings(void)
{
	static const char good[] = "av: manual.player_rate=44100\nav: manual.buffer_frames=4800\n"
	                           "av: manual.out_frames_44100=4800\nav: manual.out_frames_48000=4800\n"
	                           "av: manual.out_frames_22050=4800\n";
	static const char* const bad[] = {
		"av: manual.player_rate=44101\nav: manual.out_frames_44100=4800\nav: manual.out_frames_48000=4800\n"
		"av: manual.out_frames_22050=4800\n",
		"av: manual.player_rate=44100\nav: manual.out_frames_44100=4800\nav: manual.out_frames_48000=48000\n"
		"av: manual.out_frames_22050=4800\n",
		"av: manual.player_rate=44100\nav: manual.out_frames_44100=4800\nav: manual.out_frames_48000=4800\n",
		"xav: manual.player_rate=44100\nav: manual.out_frames_44100=4800\nav: manual.out_frames_48000=4800\n"
		"av: manual.out_frames_22050=4800\n",
	};
	BOOL ok = judge_probe("manual", 0, good, TRUE, PROBE_SECONDS) == PROBE_OK && judge_probe("manual", 0, good, FALSE, PROBE_SECONDS) == PROBE_OK;
	for (size_t i = 0; i < ARRAYSIZE(bad); i++)
		ok = ok && judge_probe("manual", 0, bad[i], TRUE, PROBE_SECONDS) == PROBE_FAIL && judge_probe("manual", 0, bad[i], FALSE, PROBE_SECONDS) == PROBE_FAIL;
	g_why[0] = '\0';
	self_done(7, ok, "probe readings: exact ones pass, near misses fail, with and without a device");
}

/* 8: a probe child that hangs is killed at its upper bound and is a FAIL. */
static void selfcheck_hang_killed(void)
{
	char out[256];
	struct timespec t0;
	struct timespec t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	const int rc = run_probe("selftest-hang", out, sizeof(out), 2);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	const long secs = (long)(t1.tv_sec - t0.tv_sec);
	const BOOL reaped = kill(g_lastProbePid, 0) != 0 && errno == ESRCH;
	const ProbeVerdict v = judge_probe("manual", rc, out, FALSE, 2);
	/* the explanation names the bound this call used (2), not PROBE_SECONDS */
	const BOOL namesBound = strstr(g_why, "within 2 s") != NULL;
	g_why[0] = '\0';
	(void)printf("  hang child: rc=%d after %ld s, reaped %s -> %s\n", rc, secs, reaped ? "yes" : "no",
	             v == PROBE_FAIL ? "FAIL" : "not FAIL");
	self_done(8, rc == PROBE_TIMED_OUT && secs >= 2 && secs < 10 && reaped && v == PROBE_FAIL && namesBound,
	          "a hanging probe is killed at its bound and is a FAIL");
}

/* ==================================================================================== *
 * main
 * ==================================================================================== */

static int verdict_error(const char* what)
{
	(void)printf("rdpsnd-check: ERROR %s -- this run cannot judge the rdpsnd channel\n", what);
	return CHECK_ERROR;
}

static BOOL loaded_from_prefix(const char* prefix, char* loaded, size_t loadedSize)
{
	Dl_info info = { 0 };
	if (!dladdr((const void*)(uintptr_t)freerdp_client_context_new, &info) || !info.dli_fname)
		return FALSE;
	char realLib[PATH_MAX];
	char prefixLib[PATH_MAX];
	char realPrefixLib[PATH_MAX];
	if (!realpath(info.dli_fname, realLib))
		return FALSE;
	(void)snprintf(loaded, loadedSize, "%s", realLib);
	if (snprintf(prefixLib, sizeof(prefixLib), "%s/lib", prefix) >= (int)sizeof(prefixLib))
		return FALSE;
	if (!realpath(prefixLib, realPrefixLib))
		return FALSE;
	const size_t len = strlen(realPrefixLib);
	return (strncmp(realLib, realPrefixLib, len) == 0) && (realLib[len] == '/');
}

int main(int argc, char* argv[])
{
	if (argc == 3 && strcmp(argv[1], "--av-probe") == 0)
		return rdpsnd_av_probe_main(argv[2]);
	if (argc < 4 || argc - 2 > MAX_ARGS)
		return verdict_error("usage: rdpsnd-check <freerdp-prefix> RDPSND_CHANNEL_NAME <arg> ...");
	if (strcmp(argv[2], "RDPSND_CHANNEL_NAME") != 0)
		return verdict_error("the vector's first element is not the token RDPSND_CHANNEL_NAME");
	g_productArgv[g_productArgc++] = RDPSND_CHANNEL_NAME;
	for (int i = 3; i < argc; i++)
		g_productArgv[g_productArgc++] = argv[i];
	{
		const char* sw = getenv(TEST_SWITCH);
		if (sw && strcmp(sw, "1") == 0)
			g_testNoDevice = TRUE;
		else if (sw && sw[0] != '\0')
			return verdict_error(TEST_SWITCH " is set to something other than 1");
	}
	uint32_t selfSize = sizeof(g_self);
	char selfRaw[PATH_MAX];
	if (_NSGetExecutablePath(selfRaw, &selfSize) != 0 || !realpath(selfRaw, g_self))
		return verdict_error("could not resolve this binary's own path");

	char loaded[PATH_MAX] = "";
	if (!loaded_from_prefix(argv[1], loaded, sizeof(loaded)))
	{
		(void)printf("rdpsnd-check: ERROR libfreerdp-client3 was loaded from '%s', not from %s/lib -- this run "
		             "cannot judge that prefix\n",
		             loaded, argv[1]);
		return CHECK_ERROR;
	}
	(void)printf("rdpsnd-check: FreeRDP %s, libfreerdp-client3 loaded from %s\n", freerdp_get_version_string(),
	             loaded);
	(void)printf("rdpsnd-check: product vector:");
	for (int i = 0; i < g_productArgc; i++)
		(void)printf(" %s", g_productArgv[i]);
	(void)printf("\n");

	/* The channel's own log lines go nowhere unless asked for (RDPSND_CHECK_LOG=1): the case lines
	 * are the judgement. */
	{
		const char* show = getenv("RDPSND_CHECK_LOG");
		wLog* root = WLog_GetRoot();
		if (!root || !WLog_SetLogLevel(root, (show && strcmp(show, "1") == 0) ? WLOG_DEBUG : WLOG_OFF))
			return verdict_error("could not set the log level");
	}

	/* What rdpsnd_process_addin_args (channels/rdpsnd/client/rdpsnd_main.c) makes of the vector's
	 * format: / channel: / rate: arguments, recomputed here for the table printout only. */
	memset(&g_productFilter, 0, sizeof(g_productFilter));
	for (int i = 1; i < g_productArgc; i++)
	{
		if (strncmp(g_productArgv[i], "format:", 7) == 0)
			g_productFilter.wFormatTag = (UINT16)strtoul(g_productArgv[i] + 7, NULL, 0);
		else if (strncmp(g_productArgv[i], "channel:", 8) == 0)
			g_productFilter.nChannels = (UINT16)strtoul(g_productArgv[i] + 8, NULL, 0);
		else if (strncmp(g_productArgv[i], "rate:", 5) == 0)
			g_productFilter.nSamplesPerSec = (UINT32)strtoul(g_productArgv[i] + 5, NULL, 0);
	}
	for (size_t i = 0; i < TABLE_ROWS; i++)
		g_tableFmts[i] = g_table[i].fmt;

	memset(&g_wts, 0, sizeof(g_wts));
	g_wts.pVirtualChannelWrite = fake_wts_write;
	g_wts.pVirtualChannelOpen = fake_wts_open;
	g_wts.pVirtualChannelClose = fake_wts_close;
	g_wts.pVirtualChannelQuery = fake_wts_query;
	g_wts.pFreeMemory = fake_wts_free;
	if (!WTSRegisterWtsApiFunctionTable(&g_wts))
		return verdict_error("could not register the WTS API table the server encoder writes through");

	RDP_CLIENT_ENTRY_POINTS entry = { 0 };
	entry.Version = RDP_CLIENT_INTERFACE_VERSION;
	entry.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	entry.ContextSize = sizeof(rdpClientContext);
	g_context = freerdp_client_context_new(&entry);
	if (!g_context)
		return verdict_error("could not create the client context");
	/* After the context: freerdp_client_context_new registers FreeRDP's own provider (client.c). */
	g_prevProvider = freerdp_get_current_addin_provider();
	if (!g_prevProvider || freerdp_register_addin_provider(wrap_provider, 0) != 0)
		return verdict_error("could not install the addin provider in front of FreeRDP's");
	if (freerdp_settings_get_bool(g_context->settings, FreeRDP_SynchronousStaticChannels))
		return verdict_error("SynchronousStaticChannels is TRUE in a fresh context; the App leaves it FALSE");

	g_serverEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
	g_server = rdpsnd_server_context_new(NULL);
	if (!g_serverEvent || !g_server)
		return verdict_error("could not create the server encoder");
	g_serverOutLen = 0;
	if (g_server->Initialize(g_server, FALSE) != CHANNEL_RC_OK)
		return verdict_error("the server encoder's Initialize (no own thread) failed");
	g_serverOutLen = 0;
	{
		const OSStatus st = default_output_device_query(&g_realHasOutputDevice);
		if (st != noErr)
		{
			char buf[96];
			(void)snprintf(buf, sizeof(buf), "the CoreAudio default output device query failed (OSStatus %d)",
			               (int)st);
			return verdict_error(buf);
		}
	}
	g_hasOutputDevice = g_testNoDevice ? FALSE : g_realHasOutputDevice;
	(void)printf("rdpsnd-check: default output device %s (CoreAudio)%s\n", g_realHasOutputDevice ? "present" : "absent",
	             g_testNoDevice ? "; TEST SWITCH " TEST_SWITCH "=1: judged as absent" : "");

	selfcheck_comparator();
	selfcheck_heap_meter();
	selfcheck_gate();
	selfcheck_barrier();
	selfcheck_no_device_skips();
	selfcheck_crash_fails();
	selfcheck_readings();
	selfcheck_hang_killed();
	const size_t selfRan = popcount_u(g_selfRanMask);
	const size_t selfPassed = popcount_u(g_selfPassMask);
	const unsigned allSelf = ((1u << (EXPECTED_SELF_CHECKS + 1u)) - 1u) & ~1u;

	static const char* const fakeArgv[] = { RDPSND_CHANNEL_NAME, "sys:fake" };
	const char* noChannelArgv[MAX_ARGS];
	int noChannelArgc = 0;
	for (int i = 0; i < g_productArgc; i++)
		if (strncmp(g_productArgv[i], "channel:", 8) != 0)
			noChannelArgv[noChannelArgc++] = g_productArgv[i];

	size_t n = 0;
	case_product_loads(++n);
	case_product_table(++n);
	case_product_header(++n);
	case_eight_bit_only(++n);
	case_eight_bit_played(++n);
	case_rate_played(++n, 48000, "Q3 48 kHz picked: device opened at 48 kHz, bytes passed raw");
	case_rate_played(++n, 22050, "Q3 22.05 kHz picked: device opened at 22.05 kHz, bytes raw");
	case_av_probe(++n, "manual", "Q3 AV offline render: player at 44.1 kHz, no rate conversion");
	case_av_probe(++n, "graph", "Q3 AV backend graph: player 44.1 kHz/2 ch, 1 ch raises");
	case_open_failure(++n);
	case_open_control(++n);
	case_table_for(++n, fakeArgv, (int)ARRAYSIZE(fakeArgv), EXPECT_FAKE, "Q5 rdpsnd sys:fake (Off with rdpdr)",
	               "Q5 sys:fake (Off's FreeRDP default) offers every format");
	if (noChannelArgc == g_productArgc)
	{
		harness(FALSE, "the product vector has no channel: argument to drop");
		finish(++n, "vector without channel:2 also offers 1-channel PCM");
	}
	else
		case_table_for(++n, noChannelArgv, noChannelArgc, EXPECT_NO_CHANNEL_FILTER, "without channel:2",
		               "vector without channel:2 also offers 1-channel PCM");
	case_without_format_tag(++n);

	rdpsnd_server_context_free(g_server);
	(void)CloseHandle(g_serverEvent);
	freerdp_client_context_free(g_context);

	if (g_harnessErrors != 0)
	{
		char buf[128];
		(void)snprintf(buf, sizeof(buf), "%zu case(s) hit a harness fault (see the case lines)", g_harnessErrors);
		return verdict_error(buf);
	}
	if (g_casesRun != EXPECTED_CASES || g_selfRanMask != allSelf)
	{
		char buf[160];
		(void)snprintf(buf, sizeof(buf), "ran %zu cases and %zu self-checks, expected %u and %u", g_casesRun, selfRan,
		               EXPECTED_CASES, EXPECTED_SELF_CHECKS);
		return verdict_error(buf);
	}
	if (g_selfPassMask != g_selfRanMask)
	{
		char buf[160];
		(void)snprintf(buf, sizeof(buf), "%zu of %zu self-checks failed, so the cases would not be evidence",
		               selfRan - selfPassed, selfRan);
		return verdict_error(buf);
	}
	/* A skip is only ever "no default output device": with one present, any skip is a FAIL (the
	 * cross-check that keeps a skip condition from going always-true unnoticed). */
	if (!g_testNoDevice && g_realHasOutputDevice && g_casesSkipped != 0)
	{
		(void)printf("case --: %zu case(s) skipped although CoreAudio reports a default output device -> FAIL\n",
		             g_casesSkipped);
		g_casesFailed += g_casesSkipped;
	}
	if (g_testNoDevice && g_casesSkipped != 1)
	{
		(void)printf("case --: %zu case(s) skipped under the test switch, expected exactly the graph probe -> FAIL\n",
		             g_casesSkipped);
		g_casesFailed++;
	}
	if (g_casesFailed != 0)
	{
		(void)printf("rdpsnd-check: FAIL %zu/%zu cases (see the case lines) -- the rdpsnd channel does not behave "
		             "as recorded for adr/0026 A-8 / A-9 / L1 m-8; self-checks %zu/%zu ok\n",
		             g_casesFailed, g_casesRun, selfPassed, selfRan);
		return CHECK_FAIL;
	}
	(void)printf("rdpsnd-check: PASS %zu/%zu cases (%zu skipped: no audio device; nothing played, no engine "
	             "started on a device), self-checks %zu/%zu ok%s\n",
	             g_casesRun - g_casesFailed, g_casesRun, g_casesSkipped, selfPassed, selfRan,
	             g_testNoDevice ? " -- TEST SWITCH " TEST_SWITCH "=1 WAS SET: device forced absent, NOT A REAL RESULT"
	                            : "");
	return CHECK_PASS;
}
