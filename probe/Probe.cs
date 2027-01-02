using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Threading.Tasks;
class P
{
    static Assembly rt = Assembly.Load("System.Runtime.WindowsRuntime, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089");
    static Type T(string n) { return Type.GetType(n + ", " + n.Substring(0, n.LastIndexOf('.')) + ", ContentType=WindowsRuntime", true); }
    static object Await(object op, Type result)
    {
        Type ext = rt.GetType("System.WindowsRuntimeSystemExtensions");
        if (result == null)
        {
            MethodInfo m = ext.GetMethods().First(x => x.Name == "AsTask" && x.GetParameters().Length == 1 && !x.IsGenericMethod && x.GetParameters()[0].ParameterType.Name == "IAsyncAction");
            ((Task)m.Invoke(null, new[] { op })).Wait();
            return null;
        }
        MethodInfo g = ext.GetMethods().First(x => x.Name == "AsTask" && x.GetParameters().Length == 1 && x.IsGenericMethod && x.GetParameters()[0].ParameterType.Name == "IAsyncOperation`1").MakeGenericMethod(result);
        Task t = (Task)g.Invoke(null, new[] { op });
        t.Wait();
        return t.GetType().GetProperty("Result").GetValue(t);
    }
    static void Main(string[] a)
    {
        try
        {
            Type sf = T("Windows.Storage.StorageFile"), pd = T("Windows.Data.Pdf.PdfDocument");
            object file = Await(sf.GetMethod("GetFileFromPathAsync").Invoke(null, new object[] { Path.GetFullPath(a[0]) }), sf);
            object doc = Await(pd.GetMethod("LoadFromFileAsync", new[] { sf }).Invoke(null, new[] { file }), pd);
            uint n = (uint)pd.GetProperty("PageCount").GetValue(doc);
            Console.WriteLine("pages " + n);
            object page = pd.GetMethod("GetPage").Invoke(doc, new object[] { 0u });
            object size = page.GetType().GetProperty("Size").GetValue(page);
            double w = (double)size.GetType().GetProperty("Width").GetValue(size);
            Type opt = T("Windows.Data.Pdf.PdfPageRenderOptions"), mem = T("Windows.Storage.Streams.InMemoryRandomAccessStream");
            object o = Activator.CreateInstance(opt);
            opt.GetProperty("DestinationWidth").SetValue(o, (uint)(w * 2));
            object s = Activator.CreateInstance(mem);
            Type ras = T("Windows.Storage.Streams.IRandomAccessStream");
            Await(page.GetType().GetMethod("RenderToStreamAsync", new[] { ras, opt }).Invoke(page, new[] { s, o }), null);
            MethodInfo asStream = rt.GetType("System.IO.WindowsRuntimeStreamExtensions").GetMethods().First(x => x.Name == "AsStream" && x.GetParameters().Length == 1 && x.GetParameters()[0].ParameterType.Name == "IRandomAccessStream");
            using (Stream st = (Stream)asStream.Invoke(null, new[] { s })) using (FileStream f = File.Create("page1.png")) { st.Position = 0; st.CopyTo(f); }
            Console.WriteLine("rendered " + new FileInfo("page1.png").Length + " width " + w);
        }
        catch (Exception x) { Console.WriteLine("FAIL " + x); Environment.Exit(1); }
    }
}
