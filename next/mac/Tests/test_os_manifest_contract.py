#!/usr/bin/env python3
"""Compile the actual production manifest validator in a bounded Mac fixture."""
import argparse,pathlib,subprocess
p=argparse.ArgumentParser();p.add_argument('work',type=pathlib.Path);p.add_argument('--source',type=pathlib.Path,default=pathlib.Path(__file__).resolve().parents[1]/'App/main.swift');p.add_argument('--shared',type=pathlib.Path,default=pathlib.Path(__file__).resolve().parents[1]/'Shared/Shared.swift');a=p.parse_args();a.work.mkdir(parents=True,exist_ok=True)
source=a.source.read_text()
shared=a.shared.read_text()
def function(signature,text=None):
 text=text or source
 start=text.index(signature);left=text.index('{',start);depth=1;i=left+1
 while depth:
  depth+=(text[i]=='{')-(text[i]=='}');i+=1
 return text[start:i]
# try-wizard#266: the version rule lives in Shared.swift (WizardShared.diskVersion / runtipiStack).
stack=next(l for l in shared.splitlines() if 'static let runtipiStack' in l)
code='import Foundation\nimport CryptoKit\nenum WizardShared {\n'+stack+'\n'+function('static func diskVersion(',shared)+'\n}\nenum WizardOSName { static let text = "WizardOS" }\nenum OSInstaller {\nstatic func error(_ s:String)->NSError { NSError(domain:"test",code:1,userInfo:[NSLocalizedDescriptionKey:s]) }\n'+function('static func sha256(of')+'\n'+function('static func verifyManifest(in')+'\n}\n'+r'''
let root=URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:root.appendingPathComponent("boot"),withIntermediateDirectories:true)
var hashes:[String:String]=[:]
for name in ["disk.img","boot/vmlinux","boot/initrd"] {
 let file=root.appendingPathComponent(name)
 try Data(("QA only "+name).utf8).write(to:file)
 hashes[name]=try OSInstaller.sha256(of:file)
}
func manifest(_ version:String,_ files:[String:String],stack:String?=nil) throws {
 var m:[String:Any]=["version":version,"files":files]
 if let stack { m["stack"]=stack }
 try JSONSerialization.data(withJSONObject:m).write(to:root.appendingPathComponent("manifest.json"))
}
for version in ["0.3.0","0.4.0"] {
 try manifest(version,hashes);try OSInstaller.verifyManifest(in:root)
 print("MANIFEST_"+version+"_PASS")
}
// try-wizard#266: a standard-install disk built from today's WizardOS (0.6.0 and up, same Runtipi stack).
for version in ["0.6.0","0.6.12","1.0.0"] {
 try manifest(version,hashes,stack:"wizard-os-0.2-runtipi");try OSInstaller.verifyManifest(in:root)
 print("MANIFEST_"+version+"_PASS")
}
let refused:[(String,String?)]=[("0.5.0","wizard-os-0.2-runtipi"),("0.6.0",nil),("0.6.0","bundled-hermes"),("0.6","wizard-os-0.2-runtipi"),("0.6.x","wizard-os-0.2-runtipi"),("0.6.-1","wizard-os-0.2-runtipi")]
for (version,stack) in refused {
 try manifest(version,hashes,stack:stack)
 do { try OSInstaller.verifyManifest(in:root);fatalError("unknown version/stack accepted: \(version) \(stack ?? "-")") } catch {}
}
var bad=hashes;bad["disk.img"]=String(repeating:"0",count:64)
try manifest("0.4.0",bad)
do { try OSInstaller.verifyManifest(in:root);fatalError("bad digest accepted") } catch {}
print("UNKNOWN_VERSION_AND_CORRUPTION_REJECTED")
'''
swift=a.work/'main.swift';swift.write_text(code)
subprocess.run(['xcrun','swiftc','-O',str(swift),'-o',str(a.work/'test')],check=True)
subprocess.run([str(a.work/'test'),str(a.work/'fixture')],check=True)
