///|
fn listing_cursor(token : String) -> (String, Bool)? {
  if token.length() < 3 || token.length() > 2050 {
    return None
  }
  let group = token.has_prefix("p-")
  if !group && !token.has_prefix("o-") {
    return None
  }
  match @core.filename_to_key(token[2:].to_owned()) {
    Some(key) if valid_object_key(key) &&
      inventory_key(key) == token[2:].to_owned() => Some((key, group))
    _ => None
  }
}

///|
async fn inventory_entries(
  config : Config,
  bucket : String,
  prefix : String,
  delimiter : String,
  start_after : String,
  cursor : (String, Bool)?,
  offset : Int32,
  maximum : Int32,
) -> Array[(String, Bool)] {
  let entries : Array[(String, Bool)] = []
  if maximum == 0 {
    return entries
  }
  let mut after = start_after
  let mut skip_group : String? = None
  if cursor is Some((key, group)) &&
    inventory_key(key).lexical_compare(inventory_key(after)) >= 0 {
    after = key
    if group {
      skip_group = Some(key)
    }
  }
  let mut skipped = 0
  while entries.length() <= maximum {
    let page = inventory_page(config, bucket, prefix, after, skip_group)
    if page.is_empty() {
      break
    }
    let mut jumped = false
    for key in page {
      after = key
      let group = if delimiter.is_empty() {
        None
      } else {
        match key[prefix.length():].split_once(delimiter) {
          Some((before, _)) => Some(prefix + before.to_owned() + delimiter)
          None => None
        }
      }
      let name = group.unwrap_or(key)
      if inventory_key(name).lexical_compare(inventory_key(start_after)) > 0 {
        if skipped < offset {
          skipped += 1
        } else {
          entries.push((name, group is Some(_)))
        }
      }
      if entries.length() > maximum {
        return entries
      }
      if group is Some(group) {
        skip_group = Some(group)
        jumped = true
        break
      }
    }
    if !jumped && page.length() < 128 {
      break
    }
  }
  entries
}
