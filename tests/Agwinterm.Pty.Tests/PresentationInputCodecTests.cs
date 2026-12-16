using Agwinterm.Pty.Proto;
using Xunit;

namespace Agwinterm.Pty.Tests;

public class PresentationInputCodecTests
{
    [Theory]
    [InlineData(1)] [InlineData(2)] [InlineData(0)]
    public async Task ShiftPunctuationPreservesTextAndConsumedModifiers(uint action)
    {
        var expected = new TerminalInput.Key(0xBA, action, 1, ":", ';', 1, ':', 0x10, 0x27);
        using var stream = new MemoryStream(PresentationInputCodec.Encode(expected, "owner", 2, 1));
        Assert.Equal(expected, (await PresentationInputCodec.ReadAsync(stream, "owner", 2, 0, default)).Input);
    }
    [Theory]
    [InlineData(0, 1, ":")] [InlineData(0, 2, ":")] [InlineData(0, 0, "")]
    [InlineData(3, 1, ":")] [InlineData(3, 2, ":")] [InlineData(3, 0, "\u001b[59;2:3u")]
    public async Task ShiftPunctuationSurvivesHostEncodingAndWslFraming(int flags, uint action, string expected)
    {
        using var core = new Agwinterm.Core.GhosttyTerminalCore(20, 5);
        core.Feed(System.Text.Encoding.ASCII.GetBytes($"\u001b[={flags}u"));
        var key = new TerminalInput.Key(0xBA, action, 1, ":", ';', 1, ':', 0x10, 0x27);
        using var wire = new MemoryStream(PresentationInputCodec.Encode(key, "owner", 2, 1));
        var decoded = await PresentationInputCodec.ReadAsync(wire, "owner", 2, 0, default);
        byte[] encoded = OwnerInputQueue.Encode(core, decoded.Input);
        Assert.Equal(System.Text.Encoding.UTF8.GetBytes(expected), encoded);
        using var pipe = new MemoryStream();
        using var frames = new WslPtyConnection.InputFrames(pipe);
        frames.Write(encoded);
        byte[] framed = pipe.ToArray();
        if (encoded.Length == 0) Assert.Empty(framed);
        else
        {
            Assert.Equal(encoded.Length, System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(framed));
            Assert.Equal(encoded, framed[4..]);
        }
    }
    [Fact]
    public async Task OwnerFollowsKittyPushPopWithinWin32InputMode()
    {
        using var core = new Agwinterm.Core.GhosttyTerminalCore(20, 5);
        var enter = new TerminalInput.Key(13, 1, 1, "", 0, 0, 13, 16, 28);
        using var wire = new MemoryStream(PresentationInputCodec.Encode(enter, "owner", 2, 1));
        var decoded = await PresentationInputCodec.ReadAsync(wire, "owner", 2, 0, default);
        var key = Assert.IsType<TerminalInput.Key>(decoded.Input);
        string Encode(TerminalInput input) => System.Text.Encoding.UTF8.GetString(OwnerInputQueue.Encode(core, input));

        core.Feed("\u001b[?9001h"u8);
        Assert.Equal("\u001b[13;28;13;1;16;1_", Encode(key));
        Assert.Equal("\u001b[13;28;13;1;16;1_", Encode(key with { Action = 2 }));
        Assert.Equal("\u001b[13;28;13;0;16;1_", Encode(key with { Action = 0 }));
        core.Feed("\u001b[>3u"u8);
        Assert.Equal("\u001b[13;2u", Encode(key));
        core.Feed("\u001b[<u"u8);
        Assert.Equal("\u001b[13;28;13;1;16;1_", Encode(key));
        core.Feed("\u001b[?9001l"u8);
        Assert.Equal("\u001b[27;2;13~", Encode(key));
    }

    [Fact]
    public void OwnerHonorsModifyOtherKeysUnderConPtyUntilReset()
    {
        using var core = new Agwinterm.Core.GhosttyTerminalCore(20, 5);
        var enter = new TerminalInput.Key(13, 1, 2, "", 0, 0, 10, 8, 28);
        string Encode(uint action = 1) =>
            System.Text.Encoding.ASCII.GetString(OwnerInputQueue.Encode(core, enter with { Action = action }));

        core.Feed("\u001b[?9001h\u001b[>4;2m"u8);
        Assert.Equal("\u001b[27;5;13~", Encode());
        Assert.Equal("\u001b[27;5;13~", Encode(2));
        Assert.Empty(Encode(0));
        core.Feed("\u001b[>3u"u8);
        Assert.Equal("\u001b[13;5u", Encode());
        core.Feed("\u001b[<u"u8);
        Assert.Equal("\u001b[27;5;13~", Encode());
        core.Feed("\u001b[>4;0m"u8);
        Assert.Equal("\u001b[13;28;10;1;8;1_", Encode());
        Assert.Equal("\u001b[13;28;10;0;8;1_", Encode(0));
    }

    [Fact]
    public void Win32RecordsPreserveTranslatedUnitsAndBypassCommittedText()
    {
        using var core = new Agwinterm.Core.GhosttyTerminalCore(20, 5);
        core.Feed("\u001b[?9001h"u8);
        string Encode(TerminalInput.Key key) => System.Text.Encoding.UTF8.GetString(OwnerInputQueue.Encode(core, key));

        Assert.Equal("\u001b[32;57;0;1;8;1_", Encode(new(32, 1, 2, " ", ' ', 0, 0, 8, 57)));
        Assert.Equal("\u001b[65;30;1092;1;0;1_", Encode(new(65, 1, 0, "ф", 'ф', 0, 'ф', 0, 30)));
        Assert.Equal("\u001b[88;45;39;1;0;1_\u001b[88;45;120;1;0;1_",
            Encode(new(88, 1, 0, "'x", 'x', 0, 0, 0, 45, "'x")));
        Assert.Equal("\u001b[17;29;0;1;260;1_", Encode(new(0xA3, 1, 2, "", 0, 0, 0, 0x100, 29)));
        Assert.Equal("\u001b[13;28;13;1;256;1_", Encode(new(13, 1, 0, "", 0, 0, 13, 0x100, 28)));
        Assert.Equal("\u001b[65;30;65;1;160;1_", Encode(new(65, 1, 48, "A", 'a', 0, 'A', 0, 30)));
        Assert.Equal("\u001b[65;30;55357;1;0;1_\u001b[65;30;56832;1;0;1_",
            Encode(new(65, 1, 0, "😀", 'a', 0, 0, 0, 30, "😀")));
        Assert.Equal("漢😀", Encode(new(0, 1, 0, "漢😀", '漢', 0, 0, 0, 0, "漢😀")));
    }

    [Fact]
    public async Task DisplayMutationIsDistinctFromRawChildInput()
    {
        byte[] bytes=[27,(byte)'[',(byte)'2',(byte)'J'];
        using var stream=new MemoryStream(PresentationInputCodec.Encode(new TerminalInput.Command(new TerminalCommand.InjectOutput(bytes)),"owner",2,1));
        var decoded=await PresentationInputCodec.ReadAsync(stream,"owner",2,0,default);
        var command=Assert.IsType<TerminalInput.Command>(decoded.Input);
        Assert.Equal(bytes,Assert.IsType<TerminalCommand.InjectOutput>(command.Value).Bytes.ToArray());
        Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Decode(new PresentationInput {
            Incarnation="owner",AttachmentEpoch=2,Sequence=1,Kind=9,OwnerCommand=new() { Kind=4,Rows=-1 }
        },"owner",2,0));
    }

    [Fact]
    public async Task MouseCarriesBothPixelAndCellPositionsForOwnerModeSelection()
    {
        var expected=new TerminalInput.Mouse(0,1,0,31,47,9,19,3,2);
        using var stream=new MemoryStream(PresentationInputCodec.Encode(expected,"owner",1,1));
        Assert.Equal(expected,(await PresentationInputCodec.ReadAsync(stream,"owner",1,0,default)).Input);
    }
    [Fact]
    public async Task ViewportRoundTripsWithItsGenerationAndPhysicalCellSize()
    {
        var expected=new TerminalInput.Viewport(12,120,40,9,19,500,true);
        using var stream=new MemoryStream(PresentationInputCodec.Encode(expected,"owner",2,1));
        var actual=await PresentationInputCodec.ReadAsync(stream,"owner",2,0,default);
        Assert.Equal(expected,actual.Input);
    }
    [Theory]
    [InlineData(0,80,24,9,19,0)]
    [InlineData(1,10000,10000,9,19,0)]
    [InlineData(1,80,24,0,19,0)]
    [InlineData(1,80,24,9,65536,0)]
    [InlineData(1,80,24,9,19,-1)]
    public void ViewportBoundsAreValidatedBeforeSending(int revision,int cols,int rows,int width,int height,int scroll)
        => Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Encode(new TerminalInput.Viewport((ulong)revision,cols,rows,width,height,scroll,true),"owner",1,1));

    [Fact]
    public void OversizedUtf8KeyIsRejectedBeforeItCanFaultTheOwnerWriter()
    {
        string text=new('é',2049);
        var key=new TerminalInput.Key(0,1,0,text,0,0,0,0,0);
        Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Encode(key,"owner",1,1));
        var message=new PresentationInput { Incarnation="owner",AttachmentEpoch=1,Sequence=1,Kind=1,Text=text };
        Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Decode(message,"owner",1,0));
    }
    [Fact]
    public async Task InputRoundTripsWithoutChangingWindowsTranslation()
    {
        TerminalInput expected=new TerminalInput.Key(65,2,6,"é",97,0,0,10,30,"´a");
        using var stream=new MemoryStream(PresentationInputCodec.Encode(expected,"owner",2,1));
        var actual=await PresentationInputCodec.ReadAsync(stream,"owner",2,0,default);
        Assert.Equal(expected,actual.Input); Assert.Equal(1ul,actual.Sequence);
    }
    [Theory]
    [InlineData("replacement",1ul,1ul)]
    [InlineData("owner",2ul,1ul)]
    [InlineData("owner",1ul,0ul)]
    [InlineData("owner",1ul,2ul)]
    public void IdentityAndExactOrderAreRequired(string incarnation,ulong epoch,ulong sequence)
    {
        var p=new PresentationInput { Incarnation=incarnation,AttachmentEpoch=epoch,Sequence=sequence,Kind=5 };
        Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Decode(p,"owner",1,0));
    }
    [Fact]
    public async Task RawBytesAreNeverReencoded()
    {
        byte[] bytes=[0,27,255,13,10];
        using var stream=new MemoryStream(PresentationInputCodec.Encode(new TerminalInput.Raw(bytes),"owner",1,1));
        var result=await PresentationInputCodec.ReadAsync(stream,"owner",1,0,default);
        Assert.Equal(bytes,Assert.IsType<TerminalInput.Raw>(result.Input).Bytes.ToArray());
    }
    [Fact]
    public void InvalidMouseCoordinatesAreRejected()
    {
        var p=new PresentationInput { Incarnation="owner",AttachmentEpoch=1,Sequence=1,Kind=4,CellWidth=8,CellHeight=18,X=float.NaN };
        Assert.Throws<InvalidDataException>(()=>PresentationInputCodec.Decode(p,"owner",1,0));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(7)]
    [InlineData(65536)]
    public void BufferedReaderHandlesPartialAndCombinedRecords(int maximumRead)
    {
        var records=Enumerable.Range(1,25).SelectMany(i=>PresentationInputCodec.Encode(new TerminalInput.Text("text"+i),"owner",1,(ulong)i)).ToArray();
        using var stream=new ShortReadStream(records,maximumRead);
        var reader=new PresentationInputReader(stream);
        for(ulong i=0;i<25;i++) Assert.Equal(new TerminalInput.Text("text"+(i+1)),reader.Read("owner",1,i,default).Input);
        Assert.Throws<EndOfStreamException>(()=>reader.Read("owner",1,25,default));
    }
    private sealed class ShortReadStream(byte[] bytes,int maximum) : MemoryStream(bytes)
    {
        public override ValueTask<int> ReadAsync(Memory<byte> buffer,CancellationToken cancellation=default)
            => base.ReadAsync(buffer[..Math.Min(buffer.Length,maximum)],cancellation);
    }
}
