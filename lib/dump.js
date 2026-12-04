// util.dumpSchemas 실행. 입력은 환경변수로 받는다 (따옴표 이스케이프 문제 회피)
//   MSB_SCHEMAS : JSON 배열   ["s1","s2"]
//   MSB_OUTPUT  : 출력 디렉터리 (존재하지 않거나 비어 있어야 함)
//   MSB_OPTIONS : JSON 객체   dumpSchemas 옵션
var schemas = JSON.parse(os.getenv("MSB_SCHEMAS"));
var output = os.getenv("MSB_OUTPUT");
var options = JSON.parse(os.getenv("MSB_OPTIONS"));

println("[dump.js] schemas=" + JSON.stringify(schemas) + " output=" + output);
println("[dump.js] options=" + JSON.stringify(options));
util.dumpSchemas(schemas, output, options);
println("[dump.js] done");
