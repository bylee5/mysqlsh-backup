// util.loadDump 실행.
//   MSB_INPUT   : 덤프 디렉터리
//   MSB_OPTIONS : JSON 객체   loadDump 옵션
var input = os.getenv("MSB_INPUT");
var options = JSON.parse(os.getenv("MSB_OPTIONS"));

println("[load.js] input=" + input);
println("[load.js] options=" + JSON.stringify(options));
util.loadDump(input, options);
println("[load.js] done");
