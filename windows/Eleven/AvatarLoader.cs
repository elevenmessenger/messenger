using System.Collections.Concurrent;
using System.Runtime.InteropServices.WindowsRuntime;
using Eleven.Core;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Storage.Streams;

namespace Eleven;

// Fetches an encrypted avatar blob and decrypts it on-device with the key carried in
// the AvatarSource — the instance key for a member's profile photo, the thread key
// for a group photo. The server only ever serves ciphertext; the key never leaves
// the device. Mirrors ios/LChat/AvatarLoader.swift + avatarFor/threadAvatarFor.
public static class AvatarLoader
{
    private static readonly ConcurrentDictionary<string, byte[]> Cache = new();
    private static readonly HttpClient Http = new();

    /// Fetch + decrypt an avatar's raw image bytes (cached by blob id), or null.
    public static async Task<byte[]?> LoadBytesAsync(AvatarSource src)
    {
        if (Cache.TryGetValue(src.BlobId, out var cached)) return cached;
        try
        {
            var url = new UriBuilder(new Uri(src.BaseUri, $"/api/blob/{Uri.EscapeDataString(src.BlobId)}"))
            { Query = $"token={Uri.EscapeDataString(src.Token)}" }.Uri;
            var enc = await Http.GetByteArrayAsync(url);
            var plain = GroupKey.FromBase64Url(src.KeyB64).DecryptBytes(enc);
            Cache[src.BlobId] = plain;
            return plain;
        }
        catch { return null; }
    }

    /// Fetch, decrypt, and decode to a BitmapImage. MUST be awaited on the UI thread
    /// (BitmapImage is a UI object).
    public static async Task<BitmapImage?> LoadAsync(AvatarSource src)
    {
        var bytes = await LoadBytesAsync(src);
        return bytes is null ? null : await BitmapFromBytesAsync(bytes);
    }

    /// Decode raw image bytes to a BitmapImage (UI thread only).
    public static async Task<BitmapImage> BitmapFromBytesAsync(byte[] bytes)
    {
        var img = new BitmapImage();
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(bytes.AsBuffer());
        stream.Seek(0);
        await img.SetSourceAsync(stream);
        return img;
    }
}
