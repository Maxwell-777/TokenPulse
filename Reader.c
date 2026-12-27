#include "Reader.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zstd.h>
#define BLOCK 262144
#define PEEK 768
static int extract_ts(const char *buf, char *out, size_t max_out) {
    const char *p = strstr(buf, "\"timestamp\"");
    if (!p) return 0;
    p = strchr(p + 11, '"');
    if (!p) return 0;
    p++;
    size_t n = 0;
    while (*p && *p != '"' && n + 1 < max_out) {
        char c = *p++;
        if ((c >= '0' && c <= '9') || c == '-' || c == ':' || c == 'T' || c == 'Z' || c == '.' || c == '+') {
            out[n++] = c;
        }
    }
    out[n] = 0;
    return n >= 10;
}
static const char *detect_tool(const char *buf) {
    static const char *tools[] = {
        "CommandExecution", "FileChange", "McpToolCall",
        "CollabAgentToolCall", "ImageView", "Extension", "SubAgentActivity", NULL
    };
    for (int i = 0; tools[i]; i++) {
        if (strstr(buf, tools[i])) return tools[i];
    }
    return NULL;
}
// Only retain the beginning of each line until its record type is known.
int64_t scanUsage(const char *path, int64_t offset, int zipped, void *context, void (*emit)(void *,const void *,size_t)){
    FILE *f=fopen(path,"rb");
    if(!f)return -1;
    int64_t result=-1, committed=offset;
    ZSTD_DStream *z=zipped?ZSTD_createDStream():NULL;
    char *input=malloc(BLOCK), *output=malloc(BLOCK), *line=malloc(1024);
    size_t cap=1024, used=0, remain=1;
    int discard=0, meta_kind=0;
    const char *meta_tool=NULL;
    char meta_ts[64];
    meta_ts[0]=0;
    if(!input || !output || !line || fseeko(f,offset,SEEK_SET) || (zipped && (!z || ZSTD_isError(ZSTD_initDStream(z)))))goto done;
    for(;;){
        size_t n=fread(input,1,BLOCK,f);
        if(!n)break;
        ZSTD_inBuffer in={input,n,0};
        do {
            ZSTD_outBuffer out={output,BLOCK,0};
            if(zipped){
                remain=ZSTD_decompressStream(z,&out,&in);
                if(ZSTD_isError(remain))goto done;
            }else{out.dst=input;out.pos=in.pos=n;}
            char *p=out.dst,*end=p+out.pos;
            while(p<end){
                char *nl=memchr(p,10,end-p);
                size_t len=(nl?nl:end)-p;
                if(!discard && !meta_kind && used<PEEK){
                    size_t add=len<PEEK-used?len:PEEK-used;
                    memcpy(line+used,p,add);line[used+add]=0;
                    if(used+add==PEEK || nl){
                        int keep = strstr(line,"\"token_count\"") || strstr(line,"\"turn_context\"") ||
                           strstr(line,"\"turn_aborted\"") || strstr(line,"\"retry\"") || strstr(line,"\"error\"") || strstr(line,"\"task_complete\"") ||
                           strstr(line,"\"task_started\"") || strstr(line,"\"thread_settings_applied\"") ||
                           strstr(line,"\"session_meta\"") || strstr(line,"\"token_usage_record\"") ||
                           strstr(line,"\"rate_limit") ||
                           (strstr(line,"\"item_completed\"") && (strstr(line,"\"AgentMessage\"") || strstr(line,"\"ContextCompaction\"")));
                        if(!keep){
                            if(strstr(line,"\"type\":\"compacted\"") || strstr(line,"\"type\": \"compacted\"")){
                                if(extract_ts(line,meta_ts,sizeof(meta_ts))){ meta_kind=1; discard=1; }
                                else discard=1;
                            } else if(strstr(line,"\"item_completed\"")){
                                const char *tool = detect_tool(line);
                                if(tool && extract_ts(line,meta_ts,sizeof(meta_ts))){ meta_kind=2; meta_tool=tool; discard=1; }
                                else discard=1;
                            } else {
                                discard=1;
                            }
                        }
                    }
                }
                if(!discard && used+len>16*1024*1024)discard=1;
                if(!discard){
                    if(used+len>cap){
                        cap=2*(used+len);char *large=realloc(line,cap);
                        if(!large)goto done;
                        line=large;
                    }
                    memcpy(line+used,p,len);
                }
                used+=len;
                if(nl){
                    if(meta_kind){
                        char synth[256];
                        int slen = 0;
                        if(meta_kind==1){
                            slen = snprintf(synth,sizeof(synth),"{\"timestamp\":\"%s\",\"type\":\"_tp_meta\",\"kind\":\"compacted\"}",meta_ts);
                        } else if(meta_kind==2 && meta_tool){
                            slen = snprintf(synth,sizeof(synth),"{\"timestamp\":\"%s\",\"type\":\"_tp_meta\",\"kind\":\"tool\",\"tool\":\"%s\"}",meta_ts,meta_tool);
                        }
                        if(slen>0 && (size_t)slen<sizeof(synth)) emit(context,synth,(size_t)slen);
                    } else if(!discard && used){
                        emit(context,line,used);
                    }
                    committed+=used+1;used=0;discard=0;meta_kind=0;meta_tool=NULL;meta_ts[0]=0;p=nl+1;
                }else p=end;
            }
        }while(in.pos<in.size);
    }
    if(!ferror(f) && (!zipped || !remain)) result=zipped?ftello(f):committed;
done:
    ZSTD_freeDStream(z);free(input);free(output);free(line);fclose(f);return result;
}
