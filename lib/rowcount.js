// 테이블별 정확한 COUNT(*) 출력
//   MSB_TABLES : JSON 배열  [["schema","table"], ...]
// 출력: ROW\tschema\ttable\tcount
var tables = JSON.parse(os.getenv("MSB_TABLES"));
function q(id) { return "`" + id.replace(/`/g, "``") + "`"; }
for (var i = 0; i < tables.length; i++) {
    var s = tables[i][0], t = tables[i][1];
    var r = session.runSql("SELECT COUNT(*) FROM " + q(s) + "." + q(t)).fetchOne();
    println("ROW\t" + s + "\t" + t + "\t" + r[0]);
}
