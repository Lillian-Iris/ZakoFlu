package com.ryanheise.just_audio;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertTrue;

import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import org.junit.After;
import org.junit.Test;

public class ChannelSwapAudioProcessorTest {
    @After
    public void tearDown() {
        ChannelSwapAudioProcessor.setEnabled(false);
    }

    @Test
    public void swapsStereo16BitSamplesWhenEnabled() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        processor.configure(
                new AudioProcessor.AudioFormat(
                        44100, 2, C.ENCODING_PCM_16BIT));
        processor.flush();
        ChannelSwapAudioProcessor.setEnabled(true);

        ByteBuffer input = ByteBuffer.allocateDirect(8).order(ByteOrder.nativeOrder());
        input.putShort((short) 1);
        input.putShort((short) 2);
        input.putShort((short) 3);
        input.putShort((short) 4);
        input.flip();

        processor.queueInput(input);
        ByteBuffer output = processor.getOutput();
        assertEquals(2, output.getShort());
        assertEquals(1, output.getShort());
        assertEquals(4, output.getShort());
        assertEquals(3, output.getShort());
    }

    @Test
    public void leavesStereo16BitSamplesUntouchedWhenDisabled() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        processor.configure(
                new AudioProcessor.AudioFormat(
                        44100, 2, C.ENCODING_PCM_16BIT));
        processor.flush();
        ChannelSwapAudioProcessor.setEnabled(false);

        ByteBuffer input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder());
        input.putShort((short) 7);
        input.putShort((short) 9);
        input.flip();

        processor.queueInput(input);
        ByteBuffer output = processor.getOutput();
        assertEquals(7, output.getShort());
        assertEquals(9, output.getShort());
    }

    @Test
    public void bypassesMonoInput() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        AudioProcessor.AudioFormat format =
                new AudioProcessor.AudioFormat(44100, 1, C.ENCODING_PCM_16BIT);
        processor.configure(format);
        assertTrue(!processor.isActive());
    }

    @Test
    public void handlesEmptyInputWithoutThrowing() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        processor.configure(
                new AudioProcessor.AudioFormat(
                        44100, 2, C.ENCODING_PCM_16BIT));
        processor.flush();

        processor.queueInput(AudioProcessor.EMPTY_BUFFER);
        assertTrue(!processor.getOutput().hasRemaining());
    }

    @Test
    public void swapsStereoFloatSamplesWhenEnabled() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        processor.configure(
                new AudioProcessor.AudioFormat(
                        48000, 2, C.ENCODING_PCM_FLOAT));
        processor.flush();
        ChannelSwapAudioProcessor.setEnabled(true);

        ByteBuffer input = ByteBuffer.allocateDirect(16).order(ByteOrder.nativeOrder());
        input.putFloat(0.25f);
        input.putFloat(-0.5f);
        input.putFloat(0.75f);
        input.putFloat(1.0f);
        input.flip();

        processor.queueInput(input);
        ByteBuffer output = processor.getOutput();
        assertEquals(-0.5f, output.getFloat(), 0.0f);
        assertEquals(0.25f, output.getFloat(), 0.0f);
        assertEquals(1.0f, output.getFloat(), 0.0f);
        assertEquals(0.75f, output.getFloat(), 0.0f);
    }

    @Test
    public void switchesBetweenSwapAndPassThroughWhileActive() throws Exception {
        ChannelSwapAudioProcessor processor = new ChannelSwapAudioProcessor();
        processor.configure(
                new AudioProcessor.AudioFormat(
                        44100, 2, C.ENCODING_PCM_16BIT));
        processor.flush();

        ChannelSwapAudioProcessor.setEnabled(true);
        processor.queueInput(stereoPair(1, 2));
        ByteBuffer swapped = processor.getOutput();
        assertEquals(2, swapped.getShort());
        assertEquals(1, swapped.getShort());

        ChannelSwapAudioProcessor.setEnabled(false);
        processor.queueInput(stereoPair(3, 4));
        ByteBuffer passthrough = processor.getOutput();
        assertEquals(3, passthrough.getShort());
        assertEquals(4, passthrough.getShort());
    }

    private static ByteBuffer stereoPair(int left, int right) {
        ByteBuffer input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder());
        input.putShort((short) left);
        input.putShort((short) right);
        input.flip();
        return input;
    }
}
