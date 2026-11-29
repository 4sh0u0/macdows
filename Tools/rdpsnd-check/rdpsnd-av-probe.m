/**
 * rdpsnd-av-probe.m: a SILENT probe of the AVFoundation node graph that FreeRDP's mac rdpsnd
 * backend builds (ThirdParty/FreeRDP/channels/rdpsnd/client/mac/rdpsnd_mac.m:193-195: one
 * AVAudioPlayerNode attached and connected to the main mixer with format nil; :331-334: each
 * buffer made as Float32, non-interleaved, at the sample rate of the format the host picked;
 * :367: scheduled on that player). It is a replica of those calls, not the backend itself: the
 * backend's own Open starts the engine on the default output device, which this check never does.
 *
 * Run only in a child process of rdpsnd-check (`rdpsnd-check --av-probe graph|manual`), so that an
 * exception or a missing device cannot take the parent down. Each mode prints "av: key=value"
 * lines and exits 0, or exits 3 when the graph could not be built.
 *   graph  : the backend's non-manual engine, never started: the player's output sample rate after
 *            connect:format:nil, and whether scheduleBuffer accepts 2-channel buffers at 44.1, 48
 *            and 22.05 kHz and refuses a 1-channel one. Touches the output unit (no sound: nothing
 *            starts), so it can fail where there is no audio device.
 *   manual : the same graph in offline manual rendering mode (no device at all), started and
 *            rendered into memory: how many output frames a 4800-frame buffer at each rate turns
 *            into. Equal counts mean the player does no rate conversion.
 */

#import <AVFoundation/AVFoundation.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#define PROBE_FRAMES 4800u
#define RENDER_CHUNK 512u
#define RENDER_CHUNKS 40u

static const double kRates[] = { 44100.0, 48000.0, 22050.0 };

static AVAudioPCMBuffer* make_buffer(double rate, AVAudioChannelCount channels, AVAudioFrameCount frames)
{
	AVAudioFormat* format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
	                                                         sampleRate:rate
	                                                           channels:channels
	                                                        interleaved:NO];
	if (!format)
		return nil;
	AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
	if (!buffer)
		return nil;
	buffer.frameLength = frames;
	for (AVAudioChannelCount c = 0; c < channels; c++)
		for (AVAudioFrameCount i = 0; i < frames; i++)
			buffer.floatChannelData[c][i] = 0.5f;
	return buffer;
}

static int probe_graph(void)
{
	@try
	{
		AVAudioEngine* engine = [[AVAudioEngine alloc] init];
		AVAudioPlayerNode* player = [[AVAudioPlayerNode alloc] init];
		if (!engine || !player)
			return 3;
		[engine attachNode:player];
		[engine connect:player to:engine.mainMixerNode format:nil];
		const double playerRate = [player outputFormatForBus:0].sampleRate;
		const unsigned playerChannels = (unsigned)[player outputFormatForBus:0].channelCount;
		(void)printf("av: graph.player_rate=%.0f\n", playerRate);
		(void)printf("av: graph.player_channels=%u\n", playerChannels);
		for (size_t i = 0; i < sizeof(kRates) / sizeof(kRates[0]); i++)
		{
			AVAudioPCMBuffer* buffer = make_buffer(kRates[i], 2, 64);
			BOOL accepted = NO;
			@try
			{
				[player scheduleBuffer:buffer completionHandler:nil];
				accepted = YES;
			}
			@catch (NSException* ex)
			{
				accepted = NO;
			}
			(void)printf("av: graph.schedule_2ch_%.0f=%s\n", kRates[i], accepted ? "accepted" : "raised");
		}
		{
			AVAudioPCMBuffer* mono = make_buffer(44100.0, 1, 64);
			BOOL accepted = NO;
			@try
			{
				[player scheduleBuffer:mono completionHandler:nil];
				accepted = YES;
			}
			@catch (NSException* ex)
			{
				accepted = NO;
			}
			(void)printf("av: graph.schedule_1ch_44100=%s\n", accepted ? "accepted" : "raised");
		}
		(void)printf("av: graph.engine_running=%d\n", engine.isRunning ? 1 : 0);
		return 0;
	}
	@catch (NSException* ex)
	{
		(void)printf("av: graph.exception=1\n");
		return 3;
	}
}

static long render_nonzero_frames(double bufferRate)
{
	AVAudioEngine* engine = [[AVAudioEngine alloc] init];
	AVAudioPlayerNode* player = [[AVAudioPlayerNode alloc] init];
	AVAudioFormat* outFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
	NSError* error = nil;
	if (!engine || !player || !outFormat)
		return -1;
	if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
	                                format:outFormat
	                     maximumFrameCount:RENDER_CHUNK
	                                 error:&error])
		return -1;
	[engine attachNode:player];
	[engine connect:player to:engine.mainMixerNode format:nil];
	AVAudioPCMBuffer* buffer = make_buffer(bufferRate, 2, PROBE_FRAMES);
	if (!buffer)
		return -1;
	[player scheduleBuffer:buffer completionHandler:nil];
	if (![engine startAndReturnError:&error])
		return -1;
	[player play];
	AVAudioPCMBuffer* out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:engine.manualRenderingFormat
	                                                       frameCapacity:RENDER_CHUNK];
	long nonzero = 0;
	for (unsigned k = 0; k < RENDER_CHUNKS; k++)
	{
		if ([engine renderOffline:RENDER_CHUNK toBuffer:out error:&error] != AVAudioEngineManualRenderingStatusSuccess)
		{
			[engine stop];
			return -1;
		}
		for (AVAudioFrameCount i = 0; i < out.frameLength; i++)
		{
			if (fabsf(out.floatChannelData[0][i]) > 1e-3f)
				nonzero++;
		}
	}
	[engine stop];
	return nonzero;
}

static int probe_manual(void)
{
	@try
	{
		AVAudioEngine* engine = [[AVAudioEngine alloc] init];
		AVAudioPlayerNode* player = [[AVAudioPlayerNode alloc] init];
		AVAudioFormat* outFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
		NSError* error = nil;
		if (!engine || !player || !outFormat ||
		    ![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
		                                format:outFormat
		                     maximumFrameCount:RENDER_CHUNK
		                                 error:&error])
			return 3;
		[engine attachNode:player];
		[engine connect:player to:engine.mainMixerNode format:nil];
		(void)printf("av: manual.player_rate=%.0f\n", [player outputFormatForBus:0].sampleRate);
		(void)printf("av: manual.buffer_frames=%u\n", PROBE_FRAMES);
		for (size_t i = 0; i < sizeof(kRates) / sizeof(kRates[0]); i++)
		{
			const long frames = render_nonzero_frames(kRates[i]);
			if (frames < 0)
				return 3;
			(void)printf("av: manual.out_frames_%.0f=%ld\n", kRates[i], frames);
		}
		return 0;
	}
	@catch (NSException* ex)
	{
		(void)printf("av: manual.exception=1\n");
		return 3;
	}
}

int rdpsnd_av_probe_main(const char* mode)
{
	int rc = 3;
	@autoreleasepool
	{
		if (mode && strcmp(mode, "graph") == 0)
			rc = probe_graph();
		else if (mode && strcmp(mode, "manual") == 0)
			rc = probe_manual();
		/* Self-check children only (rdpsnd-check.c self-checks 5, 6 and 8): no AVFoundation call,
		 * each one shape of a probe that did not deliver readings. */
		else if (mode && strcmp(mode, "selftest-exception") == 0)
		{
			(void)printf("av: manual.exception=1\n");
			rc = 3;
		}
		else if (mode && strcmp(mode, "selftest-crash") == 0)
		{
			(void)fflush(stdout);
			abort();
		}
		else if (mode && strcmp(mode, "selftest-hang") == 0)
		{
			(void)fflush(stdout);
			for (;;)
				(void)sleep(60);
		}
	}
	(void)fflush(stdout);
	return rc;
}
