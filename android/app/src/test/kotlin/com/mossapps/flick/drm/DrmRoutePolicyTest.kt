package com.mossapps.flick.drm

import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WidevineSessionTrustTest {
    @Test
    fun `starts unknown and therefore protected`() {
        val trust = WidevineSessionTrust()
        assertEquals("unknown", trust.state)
        assertTrue("unknown must never route direct", !trust.isClear)
    }

    @Test
    fun `records the actual session answer`() {
        val trust = WidevineSessionTrust()
        trust.record(secure = false, level = 3)
        assertEquals("clear", trust.state)
        assertTrue(trust.isClear)
        assertEquals(3, trust.securityLevel)

        trust.record(secure = true, level = 1)
        assertEquals("secure", trust.state)
        assertTrue(!trust.isClear)
        assertEquals(1, trust.securityLevel)
    }

    @Test
    fun `reset drops a previous track's trust`() {
        val trust = WidevineSessionTrust()
        trust.record(secure = false, level = 3)
        trust.reset()
        assertEquals("unknown", trust.state)
        assertTrue(!trust.isClear)
        assertEquals(0, trust.securityLevel)
    }
}

class DrmRoutePolicyTest {
    private fun request(
        allowDirectUsb: Boolean = true,
        trustClear: Boolean = true,
        trustState: String = "clear",
        sampleMimeType: String? = MimeTypes.AUDIO_RAW,
        pcmEncoding: Int = C.ENCODING_PCM_FLOAT,
        sampleRate: Int = 44_100,
        channelCount: Int = 2,
        remapsChannels: Boolean = false,
        sourceBitDepth: Int = 16,
    ) = DrmRoutePolicy.Request(
        allowDirectUsb = allowDirectUsb,
        trustClear = trustClear,
        trustState = trustState,
        sampleMimeType = sampleMimeType,
        pcmEncoding = pcmEncoding,
        sampleRate = sampleRate,
        channelCount = channelCount,
        remapsChannels = remapsChannels,
        sourceBitDepth = sourceBitDepth,
    )

    @Test
    fun `a clear session with exact PCM routes direct`() {
        assertNull(DrmRoutePolicy.refusal(request()))
    }

    @Test
    fun `secure and unknown sessions stay on the mixer`() {
        val secure = DrmRoutePolicy.refusal(request(trustClear = false, trustState = "secure"))
        assertTrue(secure!!.contains("secure"))
        val unknown = DrmRoutePolicy.refusal(request(trustClear = false, trustState = "unknown"))
        assertTrue(unknown!!.contains("unknown"))
    }

    @Test
    fun `the user's USB preference is respected`() {
        assertEquals(
            "USB direct output is off",
            DrmRoutePolicy.refusal(request(allowDirectUsb = false)),
        )
    }

    @Test
    fun `only raw PCM can be direct`() {
        assertEquals(
            "Encoded passthrough is not a PCM path",
            DrmRoutePolicy.refusal(request(sampleMimeType = MimeTypes.AUDIO_FLAC)),
        )
    }

    @Test
    fun `channel remapping and odd channel counts stay on the mixer`() {
        assertTrue(
            DrmRoutePolicy.refusal(request(remapsChannels = true))!!.contains("remapping"),
        )
        assertTrue(
            DrmRoutePolicy.refusal(request(channelCount = 12))!!.contains("channel count"),
        )
    }

    @Test
    fun `unknown encodings and rates are refused`() {
        assertEquals(
            "Unsupported PCM encoding",
            DrmRoutePolicy.refusal(request(pcmEncoding = C.ENCODING_PCM_8BIT)),
        )
        assertEquals(
            "Unknown sample rate",
            DrmRoutePolicy.refusal(request(sampleRate = 0)),
        )
    }

    @Test
    fun `a decoder narrower than the source is refused`() {
        val reason = DrmRoutePolicy.refusal(
            request(pcmEncoding = C.ENCODING_PCM_16BIT, sourceBitDepth = 24),
        )
        assertTrue(reason!!.contains("narrower"))
    }

    @Test
    fun `float and wide integer decoders carry a 24-bit source`() {
        assertNull(
            DrmRoutePolicy.refusal(
                request(pcmEncoding = C.ENCODING_PCM_FLOAT, sourceBitDepth = 24),
            ),
        )
        assertNull(
            DrmRoutePolicy.refusal(
                request(pcmEncoding = C.ENCODING_PCM_32BIT, sourceBitDepth = 24),
            ),
        )
        assertNull(
            DrmRoutePolicy.refusal(
                request(pcmEncoding = C.ENCODING_PCM_24BIT, sourceBitDepth = 24),
            ),
        )
    }

    @Test
    fun `an unknown source depth is not a reason to refuse`() {
        assertNull(DrmRoutePolicy.refusal(request(sourceBitDepth = 0)))
    }

    @Test
    fun `encodings map to the ids the Rust engine expects`() {
        assertEquals(DrmRoutePolicy.ENCODING_S16, DrmRoutePolicy.encodingOf(C.ENCODING_PCM_16BIT))
        assertEquals(DrmRoutePolicy.ENCODING_S24, DrmRoutePolicy.encodingOf(C.ENCODING_PCM_24BIT))
        assertEquals(DrmRoutePolicy.ENCODING_S32, DrmRoutePolicy.encodingOf(C.ENCODING_PCM_32BIT))
        assertEquals(DrmRoutePolicy.ENCODING_F32, DrmRoutePolicy.encodingOf(C.ENCODING_PCM_FLOAT))
        assertNull(DrmRoutePolicy.encodingOf(C.ENCODING_INVALID))
        assertEquals(2, DrmRoutePolicy.bytesPerSample(DrmRoutePolicy.ENCODING_S16))
        assertEquals(3, DrmRoutePolicy.bytesPerSample(DrmRoutePolicy.ENCODING_S24))
        assertEquals(4, DrmRoutePolicy.bytesPerSample(DrmRoutePolicy.ENCODING_F32))
    }
}
