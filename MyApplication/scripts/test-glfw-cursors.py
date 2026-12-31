"""编译真实cursor入口和terminate接线；外置生成物、负控与有界结果收据。"""
from pathlib import Path
from datetime import datetime
import argparse,hashlib,json,subprocess,sys
from lib.host_cpp import compile_cpp

ROOT=Path(__file__).resolve().parents[1]

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out',type=Path,required=True)
    parser.add_argument('--negative-controls',action='store_true')
    args=parser.parse_args();out=args.out.resolve()
    if out==ROOT or ROOT in out.parents:parser.error('--out must be outside the source checkout')
    out.mkdir(parents=True,exist_ok=False)
    glfw=ROOT/'entry/src/main/cpp/glfw';test=ROOT/'entry/src/main/cpp/tests/host/glfw_cursor_lifecycle_test.cpp'
    core=(glfw/'glfw_compat.cpp').read_text(encoding='utf-8')
    begin='// AMCL_GLFW_TERMINATE_LIFECYCLE_BEGIN';end='// AMCL_GLFW_TERMINATE_LIFECYCLE_END'
    assert core.count(begin)==1 and core.count(end)==1
    terminate=core.split(begin)[1].split(end)[0]
    template=test.read_text(encoding='utf-8').replace('"../../glfw/glfw_compat.h"','"'+(glfw/'glfw_compat.h').as_posix()+'"')
    implementation=(glfw/'glfw_cursor.inc').read_text(encoding='utf-8')
    template=template.replace('#include "../../glfw/glfw_cursor.inc"',implementation).replace('// @AMCL_GLFW_TERMINATE@',terminate)
    # 负控只改外部副本；统一用exit(7)避免Windows断言弹出交互窗口或产生core dump。
    # 展开模板时仍读取测试真实的检查头。仅将故意失败时的处理由中止进程改为可断言的退出码。
    checks=(test.parent/'test_check.h').read_text(encoding='utf-8')
    assert checks.count('std::abort();')==1 and template.count('#include "test_check.h"')==1
    checks=checks.replace('#pragma once','').replace('std::abort();','std::exit(7);')
    template=template.replace('#include "test_check.h"',checks)
    # 版本文字和数字由同一实际兼容层给出，分别编译两个预处理分支验证。仅用 C++ 标准库检查。
    version=core[core.index('void glfwGetVersion(int* major'):core.index('void glfwDefaultWindowHints(void)')]
    for desktop,marker in [(0,'OHOS-Compat'),(1,'OHOS-Desktop')]:
        generated=out/('api-version-'+str(desktop)+'.cpp')
        original='#include "'+(glfw/'glfw_compat.h').as_posix()+'"\n'
        body=original+'#include <string>\n#define AMCL_NATIVE_DESKTOP_ONLY '+str(desktop)+'\n'+version
        body+='''int main(){
    int x=-1,y=-1,z=-1;
    glfwGetVersion(&x,&y,&z);
    const std::string actual=glfwGetVersionString();
    const std::string expected=std::to_string(x)+"."+std::to_string(y)+"."+std::to_string(z)+" @ROLE@ ";
    return x==GLFW_VERSION_MAJOR && y==GLFW_VERSION_MINOR && z==GLFW_VERSION_REVISION &&
        actual.compare(0,expected.size(),expected)==0 ? 0 : 8;
}
'''.replace('@ROLE@',marker)
        generated.write_text(body,encoding='utf8')
        binary=out/('version-'+str(desktop)+('.exe'if sys.platform=='win32'else''))
        compile_cpp(generated,binary)
        subprocess.run([str(binary)],check=True,timeout=12)
        binary.unlink()
        generated.unlink()
        print('PASS actual GLFW numeric and string versions',marker)
    variants=[('positive',template,0)]
    if args.negative_controls:
        for name,old,new in [
            ('create-null','cursor->shape = shape;','delete cursor; return nullptr;'),
            ('skip-unbind','for (auto* window : g_windows) if (window->cursor == cursor) window->cursor = nullptr;',''),
            ('skip-terminate-cleanup','    glfwOHOS_ClearCursorsLocked();',''),
            ('missing-pixels-copy','    std::memcpy(cursor->pixels.get(), image->pixels, bytes);','    std::memset(cursor->pixels.get(),0,bytes);')]:
            assert template.count(old)==1,(name,'ambiguous production anchor')
            variants.append((name,template.replace(old,new),7))
    results=[]
    try:
        for name,source,expected in variants:
            generated=out/(name+'.cpp');generated.write_text(source,encoding='utf-8',newline='\n')
            binary=out/(name+('.exe'if sys.platform=='win32'else''))
            compile_cpp(generated,binary)
            result=subprocess.run([str(binary)],capture_output=True,timeout=30)
            (out/(name+'.stdout')).write_bytes(result.stdout);(out/(name+'.stderr')).write_bytes(result.stderr)
            results.append({'name':name,'exitCode':result.returncode,'expected':expected})
            assert result.returncode==expected,results[-1]
            print('PASS',name)
            # 仅回收本轮亲建且已关闭的可再生程序；失败现场保留供诊断。
            binary.unlink();obj=out/(name+'.obj')
            if obj.exists():obj.unlink()
    finally:
        receipt={'at':datetime.now().astimezone().isoformat(),'passed':len(results)==len(variants)and all(x['exitCode']==x['expected']for x in results),'results':results,'inputs':{str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest()for p in [test,glfw/'glfw_cursor.inc',glfw/'glfw_compat.cpp']},'scope':'real cursor and terminate logic; mocked window/driver teardown boundary; no target appearance claim'}
        (out/'receipt.json').write_text(json.dumps(receipt,ensure_ascii=False,indent=2)+'\n',encoding='utf-8')

if __name__=='__main__':main()
