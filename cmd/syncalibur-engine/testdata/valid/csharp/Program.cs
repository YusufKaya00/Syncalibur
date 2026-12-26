#region Don't (panic
using System;
#if DEBUG
class Program : Base {
#else
class Program {
#endif
    const string Dir = @"C:\dir\", Quote = @"say ""hi"" {";
    static readonly char Open = '{', Tick = '\'';
    static void Main() {
        var d = new { a = 1 };
        Console.WriteLine($"it's {d.a:N2} {{ {Dir}");
        Console.WriteLine($@"{Dir}\{Quote}");
        var json = """{ "a": "(" """;
    }
}
#endregion
