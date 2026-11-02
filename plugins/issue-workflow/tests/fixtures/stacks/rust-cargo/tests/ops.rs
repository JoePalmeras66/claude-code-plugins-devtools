use calc::add;

#[test]
fn add_two_positives() {
    assert_eq!(add(2, 3), 5);
}

#[test]
fn add_negative() {
    assert_eq!(add(-2, 1), -1);
}
