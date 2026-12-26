/* outer /* nested ( */ ( */
fn longest<'a>(x: &'a str, y: &'a str) -> &'a str {
    let quote = '"';
    let brace = '{';
    let tick = '\'';
    let raw = r#"a "quoted" { \"#;
    let bytes = (b'(', br"\(", "multi
        line { it's");
    if x.len() > y.len() { x } else { y } // don't {
}
