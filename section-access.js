const bonusRoles = ['senior','leader','minister','admin','developer'];
const passRoles = [...bonusRoles,'officer','swat_commander','fbi_hrt_director'];

function hasRole(user, allowed) {
  return [user.role,...(user.roles ?? []).map(entry => entry.role)].some(role => allowed.includes(role));
}

export const hasBonusAccess = user => hasRole(user, bonusRoles);
export const hasBattlePassAccess = user => hasRole(user, passRoles);
