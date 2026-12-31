module main
import model
struct Controller {
	env model.Config
}
fn (mut api Controller) list_states(mut ctx model.Context) int {
	states := ['al', 'ap', 'ba', 'ce', 'es', 'ma', 'pa', 'pb', 'pe', 'pi', 'pr', 'rj', 'rn', 'rs',
		'sc', 'se', 'sp']
	println(api.env.port)
	println(ctx.ip)
	return states.len
}

fn main() {
	mut api := Controller{model.Config{3330}}
	mut ctx := model.Context{ip: 'localhost'}
	println(api.list_states(mut ctx))
}
