import {build} from 'esbuild';
import {mkdir,copyFile,rm} from 'node:fs/promises';
await rm('dist',{recursive:true,force:true});await mkdir('dist',{recursive:true});
await Promise.all(['index.html','styles.css'].map(f=>copyFile('src/'+f,'dist/'+f)));
await build({entryPoints:['src/app.mjs'],outfile:'dist/app.mjs',bundle:true,format:'esm',platform:'browser',target:['es2022'],minify:true});
