using System.Text;
using AgentsMessager;

Console.InputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false);
Console.OutputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false);
Console.Out.NewLine = "\n";
Console.Error.NewLine = "\n";
if (OperatingSystem.IsWindows())
    Identity.Protector = new WindowsSecrets();  // before anything reads or creates an identity
return await CLI.Run(args);
