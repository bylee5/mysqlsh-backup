// SQL 한 문장을 실행하고 결과를 탭 구분 텍스트로 출력 (헤더 없음, NULL -> \N)
//   MSB_SQL : 실행할 SQL
// 결과가 아닌 출력과 섞이지 않도록 각 행 앞에 "ROW\t" 접두어를 붙이고,
// 셸 쪽(common.sh의 sh_query)에서 이 접두어가 붙은 행만 골라낸다.
var sql = os.getenv("MSB_SQL");
var res = session.runSql(sql);
var n = res.getColumnCount();
var row;
while ((row = res.fetchOne())) {
    var cols = [];
    for (var i = 0; i < n; i++) {
        var v = row[i];
        cols.push(v === null ? "\\N" : String(v));
    }
    println("ROW\t" + cols.join("\t"));
}
