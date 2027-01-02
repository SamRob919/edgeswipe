using System;
using System.IO;
using System.Threading.Tasks;
using Windows.Data.Pdf;
using Windows.Storage;
using Windows.Storage.Streams;
class P
{
    static void Main(string[] a)
    {
        try
        {
            StorageFile f = StorageFile.GetFileFromPathAsync(Path.GetFullPath(a[0])).AsTask().Result;
            PdfDocument d = PdfDocument.LoadFromFileAsync(f).AsTask().Result;
            Console.WriteLine("pages " + d.PageCount);
            using (PdfPage p = d.GetPage(0))
            using (InMemoryRandomAccessStream s = new InMemoryRandomAccessStream())
            {
                PdfPageRenderOptions o = new PdfPageRenderOptions();
                o.DestinationWidth = (uint)(p.Size.Width * 2);
                p.RenderToStreamAsync(s, o).AsTask().Wait();
                using (Stream n = s.AsStream()) using (FileStream w = File.Create("page1.png")) { n.Position = 0; n.CopyTo(w); }
            }
            Console.WriteLine("rendered " + new FileInfo("page1.png").Length);
        }
        catch (Exception x) { Console.WriteLine("FAIL " + x); Environment.Exit(1); }
    }
}
